# Send-TabletRootfs.ps1
# Windows 11 Home (PowerShell 5.1) framed raw-binary USB CDC-ACM sender for
# CyberDeck OS Phase 14B microSD-free RAM-resident Debian 13 boot.
#
# PROTOCOL: CDFT v1 (16-byte LE header + <=4096-byte payload + IEEE CRC-32)
#   - Fixed binary opcodes only (HELLO/DATA/FINISH/ABORT -> READY/ACK/VERIFY).
#   - Zero arbitrary remote command execution.
#   - End-to-end exact byte count and SHA-256 verification.
#   - Supports staged validation: 1K -> 1M -> 16M -> ROOTFS (or AllStaged).
#
# SAFETY CONTRACT:
#   - NEVER invokes adb, fastboot, or any flashing/partition-write command.
#   - Transmits payload only into the tablet's volatile RAM-resident receiver.

[CmdletBinding()]
param(
    [switch]$ListPorts,
    [string]$Port = '',
    [string]$Path = '',
    [ValidateSet('1K', '1M', '16M', 'ROOTFS', 'AllStaged')]
    [string]$Stage = 'ROOTFS',
    [string]$ExpectedSha256 = '410266f9c9320b6cedab1b189d8f99ff3cdf259789dae16f8b7db3d5b97320bb',
    [switch]$ProvisionUserPassword,
    [int]$ChunkSize = 4096,
    [int]$BaudRate = 115200,
    [int]$TimeoutMs = 15000,
    [int]$MaxRetries = 5,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($ChunkSize -lt 64 -or $ChunkSize -gt 4096) {
    throw "ChunkSize must be between 64 and 4096 bytes (got $ChunkSize)."
}
if ($TimeoutMs -lt 1000 -or $TimeoutMs -gt 120000) {
    throw "TimeoutMs must be between 1000 and 120000 (got $TimeoutMs)."
}
if ($MaxRetries -lt 1 -or $MaxRetries -gt 20) {
    throw "MaxRetries must be between 1 and 20 (got $MaxRetries)."
}

# CDFT v1 constants
[uint32]$script:CDFT_MAGIC   = 0x54464443
[byte]$script:CDFT_VERSION   = 0x01
[byte]$script:OP_HELLO       = 0x01
[byte]$script:OP_DATA        = 0x02
[byte]$script:OP_FINISH      = 0x03
[byte]$script:OP_ABORT       = 0x04
[byte]$script:OP_READY       = 0x81
[byte]$script:OP_ACK         = 0x82
[byte]$script:OP_VERIFY      = 0x83
[uint32]$script:ST_OK        = 0
[uint32]$script:ST_BAD_CRC   = 3

# Build IEEE 802.3 CRC-32 lookup table once.
$script:CrcTable = New-Object 'uint32[]' 256
for ($i = 0; $i -lt 256; $i++) {
    [uint32]$c = $i
    for ($j = 0; $j -lt 8; $j++) {
        if (($c -band 1) -ne 0) {
            $c = 0xEDB88320 -bxor ($c -shr 1)
        } else {
            $c = $c -shr 1
        }
    }
    $script:CrcTable[$i] = $c
}

function Get-Crc32 {
    param(
        [byte[]]$Header12,
        [byte[]]$Payload,
        [int]$PayloadLen
    )
    [uint32]$crc = 0xFFFFFFFF
    for ($i = 0; $i -lt 12; $i++) {
        $crc = $script:CrcTable[($crc -bxor $Header12[$i]) -band 0xFF] -bxor ($crc -shr 8)
    }
    for ($i = 0; $i -lt $PayloadLen; $i++) {
        $crc = $script:CrcTable[($crc -bxor $Payload[$i]) -band 0xFF] -bxor ($crc -shr 8)
    }
    return ([uint32]($crc -bxor 0xFFFFFFFF))
}

function Get-StageId {
    param([string]$StageName)
    switch ($StageName) {
        '1K'     { return [byte]1 }
        '1M'     { return [byte]2 }
        '16M'       { return [byte]3 }
        'ROOTFS'    { return [byte]4 }
        'PROVISION' { return [byte]5 }
        default     { throw "Unsupported stage: $StageName" }
    }
}

function Convert-HexToBytes {
    param([string]$Hex)
    $clean = $Hex.Trim().ToLowerInvariant()
    if ($clean -notmatch '^[0-9a-f]{64}$') {
        throw "ExpectedSha256 must be exactly 64 hex chars (got '$Hex')."
    }
    $bytes = New-Object 'byte[]' 32
    for ($i = 0; $i -lt 32; $i++) {
        $bytes[$i] = [Convert]::ToByte($clean.Substring($i * 2, 2), 16)
    }
    return $bytes
}

function Convert-BytesToHex {
    param([byte[]]$Bytes, [int]$Offset, [int]$Length)
    $sb = New-Object System.Text.StringBuilder ($Length * 2)
    for ($i = 0; $i -lt $Length; $i++) {
        [void]$sb.Append($Bytes[$Offset + $i].ToString('x2'))
    }
    return $sb.ToString()
}

function Get-RamBootComPorts {
    $results = @()
    try {
        $pnp = Get-CimInstance -ClassName Win32_PnPEntity -Filter "Name LIKE '%(COM%'" -ErrorAction Stop
        foreach ($dev in $pnp) {
            if ($dev.Name -match '\((COM\d+)\)') {
                $comName = $Matches[1]
                $pnpId = [string]$dev.PNPDeviceID
                $isMatch = ($pnpId -match 'CYBERDECK-RAMBOOT') -or ($dev.Name -match 'RAMBoot') -or ($pnpId -match 'VID_1D6B&PID_0104')
                $results += [PSCustomObject]@{
                    Port = $comName
                    Name = [string]$dev.Name
                    IsCyberDeckRamBoot = [bool]$isMatch
                }
            }
        }
    } catch {
        foreach ($p in [System.IO.Ports.SerialPort]::GetPortNames()) {
            $results += [PSCustomObject]@{
                Port = [string]$p
                Name = [string]$p
                IsCyberDeckRamBoot = $false
            }
        }
    }
    return $results
}

function Resolve-TargetPort {
    param([string]$ExplicitPort)
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPort)) {
        if ($ExplicitPort -notmatch '^COM\d+$') {
            throw "Invalid COM port '$ExplicitPort' (expected COM<digits>)."
        }
        return $ExplicitPort
    }
    $found = @(Get-RamBootComPorts | Where-Object { $_.IsCyberDeckRamBoot })
    if ($found.Count -eq 1) {
        return $found[0].Port
    }
    if ($found.Count -gt 1) {
        throw "Multiple CyberDeck COM ports detected; pass -Port explicitly."
    }
    throw "No CyberDeck RAMBoot COM port found. Connect tablet or specify -Port COMx."
}

function New-DeterministicPayload {
    param([int]$Length)
    $buf = New-Object 'byte[]' $Length
    # Deterministic xorshift-like pattern matching tests/vm/test_phase14b_ramboot.py
    [uint32]$state = 0x14B00001
    for ($i = 0; $i -lt $Length; $i++) {
        $state = $state -bxor ($state -shl 13)
        $state = $state -bxor ($state -shr 17)
        $state = $state -bxor ($state -shl 5)
        $buf[$i] = [byte]($state -band 0xFF)
    }
    return $buf
}

function Write-Frame {
    param(
        [System.IO.Stream]$Stream,
        [byte]$Opcode,
        [uint32]$Seq,
        [byte[]]$Payload,
        [int]$PayloadLen
    )
    $hdr = New-Object 'byte[]' 16
    [Array]::Copy([BitConverter]::GetBytes($script:CDFT_MAGIC), 0, $hdr, 0, 4)
    $hdr[4] = $script:CDFT_VERSION
    $hdr[5] = $Opcode
    [Array]::Copy([BitConverter]::GetBytes([uint16]$PayloadLen), 0, $hdr, 6, 2)
    [Array]::Copy([BitConverter]::GetBytes($Seq), 0, $hdr, 8, 4)
    $crc = Get-Crc32 -Header12 $hdr -Payload $Payload -PayloadLen $PayloadLen
    [Array]::Copy([BitConverter]::GetBytes($crc), 0, $hdr, 12, 4)
    $Stream.Write($hdr, 0, 16)
    if ($PayloadLen -gt 0) {
        $Stream.Write($Payload, 0, $PayloadLen)
    }
    $Stream.Flush()
}

function Read-Exact {
    param(
        [System.IO.Stream]$Stream,
        [byte[]]$Buffer,
        [int]$Count
    )
    $got = 0
    while ($got -lt $Count) {
        $n = $Stream.Read($Buffer, $got, $Count - $got)
        if ($n -le 0) {
            throw "Unexpected EOF on serial stream (got $got/$Count bytes)."
        }
        $got += $n
    }
}

function Read-Frame {
    param([System.IO.Stream]$Stream)
    $hdr = New-Object 'byte[]' 16
    Read-Exact -Stream $Stream -Buffer $hdr -Count 16
    $magic = [BitConverter]::ToUInt32($hdr, 0)
    if ($magic -ne $script:CDFT_MAGIC -or $hdr[4] -ne $script:CDFT_VERSION) {
        throw ("Invalid response frame header magic=0x{0:X8} ver={1}" -f $magic, $hdr[4])
    }
    $op = $hdr[5]
    $plen = [int][BitConverter]::ToUInt16($hdr, 6)
    if ($plen -gt 4096) {
        throw "Response payload too large: $plen"
    }
    $seq = [BitConverter]::ToUInt32($hdr, 8)
    $expectedCrc = [BitConverter]::ToUInt32($hdr, 12)
    $payload = New-Object 'byte[]' $plen
    if ($plen -gt 0) {
        Read-Exact -Stream $Stream -Buffer $payload -Count $plen
    }
    $actualCrc = Get-Crc32 -Header12 $hdr -Payload $payload -PayloadLen $plen
    if ($actualCrc -ne $expectedCrc) {
        throw ("Response CRC mismatch (expected=0x{0:X8} actual=0x{1:X8})" -f $expectedCrc, $actualCrc)
    }
    return [PSCustomObject]@{
        Opcode  = $op
        Seq     = $seq
        Payload = $payload
        Length  = $plen
    }
}

function Send-SingleStage {
    param(
        [System.IO.Stream]$Stream,
        [string]$StageName,
        [byte[]]$DataBytes,
        [string]$FilePath,
        [string]$ExpectHex,
        [byte]$HelloFlags = 0
    )
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        if ($null -ne $DataBytes) {
            [uint64]$totalBytes = [uint64]$DataBytes.LongLength
            $digestBytes = $sha.ComputeHash($DataBytes)
        } else {
            $fi = Get-Item -LiteralPath $FilePath
            [uint64]$totalBytes = [uint64]$fi.Length
            $fsHash = [System.IO.File]::OpenRead($FilePath)
            try {
                $digestBytes = $sha.ComputeHash($fsHash)
            } finally {
                $fsHash.Dispose()
            }
        }
    } finally {
        $sha.Dispose()
    }

    $localHex = Convert-BytesToHex -Bytes $digestBytes -Offset 0 -Length 32
    if (-not [string]::IsNullOrWhiteSpace($ExpectHex)) {
        $normExpect = $ExpectHex.Trim().ToLowerInvariant()
        if ($localHex -ne $normExpect) {
            throw "Local SHA-256 mismatch for stage ${StageName}: expected=$normExpect actual=$localHex"
        }
    }

    Write-Output ("[{0}] Sending HELLO: size={1} bytes chunk={2} sha256={3}" -f $StageName, $totalBytes, $ChunkSize, $localHex)
    $hello = New-Object 'byte[]' 48
    $hello[0] = Get-StageId -StageName $StageName
    $hello[1] = $HelloFlags
    [Array]::Copy([BitConverter]::GetBytes([uint32]$ChunkSize), 0, $hello, 4, 4)
    [Array]::Copy([BitConverter]::GetBytes($totalBytes), 0, $hello, 8, 8)
    [Array]::Copy($digestBytes, 0, $hello, 16, 32)
    Write-Frame -Stream $Stream -Opcode $script:OP_HELLO -Seq 0 -Payload $hello -PayloadLen 48

    $ready = Read-Frame -Stream $Stream
    if ($ready.Opcode -ne $script:OP_READY -or $ready.Length -ne 16) {
        throw "Expected READY frame for stage $StageName (got op=$($ready.Opcode) len=$($ready.Length))"
    }
    $readyStatus = [BitConverter]::ToUInt32($ready.Payload, 0)
    $devChunk = [int][BitConverter]::ToUInt32($ready.Payload, 4)
    [uint64]$devMax = [BitConverter]::ToUInt64($ready.Payload, 8)
    if ($readyStatus -ne $script:ST_OK) {
        throw "Device rejected HELLO for stage $StageName with status=$readyStatus"
    }
    if ($totalBytes -gt $devMax) {
        throw "Payload ($totalBytes) exceeds device RAM limit ($devMax) for stage $StageName"
    }
    $effChunk = [Math]::Min($ChunkSize, $devChunk)

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    [uint64]$sentBytes = 0
    [uint32]$seq = 0
    $buf = New-Object 'byte[]' $effChunk
    $lastReportMs = 0

    $srcStream = $null
    if ($null -eq $DataBytes) {
        $srcStream = [System.IO.File]::OpenRead($FilePath)
    }
    try {
        while ($sentBytes -lt $totalBytes) {
            [int]$take = [int][Math]::Min([uint64]$effChunk, ($totalBytes - $sentBytes))
            if ($null -ne $DataBytes) {
                [Array]::Copy($DataBytes, [int]$sentBytes, $buf, 0, $take)
            } else {
                $readTotal = 0
                while ($readTotal -lt $take) {
                    $r = $srcStream.Read($buf, $readTotal, $take - $readTotal)
                    if ($r -le 0) {
                        throw "Unexpected EOF reading local file $FilePath"
                    }
                    $readTotal += $r
                }
            }

            $acked = $false
            for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
                try {
                    Write-Frame -Stream $Stream -Opcode $script:OP_DATA -Seq $seq -Payload $buf -PayloadLen $take
                    $ack = Read-Frame -Stream $Stream
                    if ($ack.Opcode -ne $script:OP_ACK -or $ack.Length -ne 12) {
                        throw "Expected ACK (got op=$($ack.Opcode) len=$($ack.Length))"
                    }
                    $ackStatus = [BitConverter]::ToUInt32($ack.Payload, 0)
                    [uint64]$ackOffset = [BitConverter]::ToUInt64($ack.Payload, 4)
                    if ($ackStatus -eq $script:ST_OK -and $ackOffset -eq ($sentBytes + [uint64]$take)) {
                        $acked = $true
                        break
                    }
                    if ($ackStatus -eq $script:ST_BAD_CRC -and $ackOffset -eq $sentBytes) {
                        Write-Output ("[{0}] Retry seq={1} attempt={2}/{3} (CRC)" -f $StageName, $seq, $attempt, $MaxRetries)
                        continue
                    }
                    throw "Device ACK error: status=$ackStatus offset=$ackOffset expected=$($sentBytes + [uint64]$take)"
                } catch [System.TimeoutException] {
                    if ($attempt -eq $MaxRetries) { throw }
                    Write-Output ("[{0}] Retry seq={1} attempt={2}/{3} (timeout)" -f $StageName, $seq, $attempt, $MaxRetries)
                }
            }
            if (-not $acked) {
                throw "Failed to transmit chunk seq=$seq after $MaxRetries attempts."
            }

            $sentBytes += [uint64]$take
            $seq++
            if ($sw.ElapsedMilliseconds -ge ($lastReportMs + 1000) -or $sentBytes -eq $totalBytes) {
                $pct = ($sentBytes * 100.0) / $totalBytes
                $secs = [Math]::Max(0.001, $sw.Elapsed.TotalSeconds)
                $mibps = ($sentBytes / 1048576.0) / $secs
                Write-Output ("[{0}] {1,6:F2}%  {2}/{3} bytes  {4:F2} MiB/s" -f $StageName, $pct, $sentBytes, $totalBytes, $mibps)
                $lastReportMs = $sw.ElapsedMilliseconds
            }
        }
    } finally {
        if ($null -ne $srcStream) {
            $srcStream.Dispose()
        }
    }

    $empty = New-Object 'byte[]' 0
    Write-Frame -Stream $Stream -Opcode $script:OP_FINISH -Seq $seq -Payload $empty -PayloadLen 0
    $verify = Read-Frame -Stream $Stream
    if ($verify.Opcode -ne $script:OP_VERIFY -or $verify.Length -ne 44) {
        throw "Expected VERIFY frame (got op=$($verify.Opcode) len=$($verify.Length))"
    }
    $vStatus = [BitConverter]::ToUInt32($verify.Payload, 0)
    [uint64]$vBytes = [BitConverter]::ToUInt64($verify.Payload, 4)
    $vHex = Convert-BytesToHex -Bytes $verify.Payload -Offset 12 -Length 32
    if ($vStatus -ne $script:ST_OK -or $vBytes -ne $totalBytes -or $vHex -ne $localHex) {
        throw "VERIFY FAILED for stage ${StageName}: status=$vStatus bytes=$vBytes/$totalBytes sha=$vHex (expected $localHex)"
    }
    Write-Output ("[{0}] VERIFIED PASS: {1} bytes sha256={2} in {3:F2}s" -f $StageName, $vBytes, $vHex, $sw.Elapsed.TotalSeconds)
}

if ($ListPorts) {
    $ports = @(Get-RamBootComPorts)
    if ($ports.Count -eq 0) {
        Write-Output "No COM ports detected."
    } else {
        $ports | Format-Table -AutoSize
    }
    exit 0
}

if ($Stage -in @('ROOTFS', 'AllStaged')) {
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "Parameter -Path <rootfs-tablet-arm64.tar.xz> is required for Stage=$Stage."
    }
    if (-not $DryRun -and -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "File not found: $Path"
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        [void](Convert-HexToBytes -Hex $ExpectedSha256)
    }
}

if ($DryRun) {
    $planned = [ordered]@{
        mode = 'CDFT_V1_SENDER_DRY_RUN'
        protocol = 'CDFT_V1_RAW_CDC_ACM'
        port = $(if ([string]::IsNullOrWhiteSpace($Port)) { 'AUTO_DETECT_CYBERDECK_RAMBOOT' } else { $Port })
        stage = $Stage
        path = $Path
        expected_sha256 = $ExpectedSha256.ToLowerInvariant()
        chunk_size_bytes = $ChunkSize
        baud_rate = $BaudRate
        timeout_ms = $TimeoutMs
        max_retries = $MaxRetries
        dtr_enable = $true
        rts_enable = $true
        arbitrary_remote_commands = $false
        flash_or_partition_writes = $false
        usb_provision_hash_enabled = [bool]$ProvisionUserPassword
    }
    $planned | ConvertTo-Json -Depth 4
    exit 0
}

function Read-ValidatedCryptHash {
    # Hidden interactive prompt for a pre-computed salted $6$ (SHA-512) or $y$ (yescrypt) hash.
    # Never accepts or transmits a plaintext password over USB.
    $s1 = Read-Host -Prompt "Enter salted `$6`$ or `$y`$ password hash for 'cyber' (hidden)" -AsSecureString
    $s2 = Read-Host -Prompt "Confirm salted password hash (hidden)" -AsSecureString
    $b1 = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($s1)
    $b2 = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($s2)
    try {
        $h1 = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($b1).Trim()
        $h2 = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($b2).Trim()
        if ($h1 -ne $h2) {
            throw "Entered password hashes do not match."
        }
        if ($h1.Length -lt 20 -or $h1.Length -gt 256) {
            throw "Invalid crypt hash length (expected 20..256 chars)."
        }
        if ($h1 -notmatch '^\$(6|y)\$[!-9;-~]+$') {
            throw "Invalid hash format (only salted `$6`$ SHA-512 or `$y`$ yescrypt accepted; plaintext rejected)."
        }
        return [System.Text.Encoding]::ASCII.GetBytes($h1)
    } finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b1)
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b2)
    }
}

$provisionHashBytes = $null
if ($ProvisionUserPassword) {
    $provisionHashBytes = Read-ValidatedCryptHash
}

$targetPort = Resolve-TargetPort -ExplicitPort $Port
Write-Output "Opening $targetPort at $BaudRate 8N1 (DTR=true RTS=true)..."

$sp = New-Object System.IO.Ports.SerialPort ($targetPort, $BaudRate, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
$sp.DtrEnable = $true
$sp.RtsEnable = $true
$sp.ReadTimeout = $TimeoutMs
$sp.WriteTimeout = $TimeoutMs
$sp.ReadBufferSize = 65536
$sp.WriteBufferSize = 65536

$sp.Open()
try {
    $stream = $sp.BaseStream
    [byte]$rootfsFlags = $(if ($null -ne $provisionHashBytes) { [byte]1 } else { [byte]0 })
    if ($Stage -eq 'AllStaged') {
        Send-SingleStage -Stream $stream -StageName '1K' -DataBytes (New-DeterministicPayload -Length 1024) -FilePath '' -ExpectHex ''
        Send-SingleStage -Stream $stream -StageName '1M' -DataBytes (New-DeterministicPayload -Length 1048576) -FilePath '' -ExpectHex ''
        Send-SingleStage -Stream $stream -StageName '16M' -DataBytes (New-DeterministicPayload -Length 16777216) -FilePath '' -ExpectHex ''
        Send-SingleStage -Stream $stream -StageName 'ROOTFS' -DataBytes $null -FilePath $Path -ExpectHex $ExpectedSha256 -HelloFlags $rootfsFlags
    } elseif ($Stage -eq '1K') {
        Send-SingleStage -Stream $stream -StageName '1K' -DataBytes (New-DeterministicPayload -Length 1024) -FilePath '' -ExpectHex ''
    } elseif ($Stage -eq '1M') {
        Send-SingleStage -Stream $stream -StageName '1M' -DataBytes (New-DeterministicPayload -Length 1048576) -FilePath '' -ExpectHex ''
    } elseif ($Stage -eq '16M') {
        Send-SingleStage -Stream $stream -StageName '16M' -DataBytes (New-DeterministicPayload -Length 16777216) -FilePath '' -ExpectHex ''
    } else {
        Send-SingleStage -Stream $stream -StageName 'ROOTFS' -DataBytes $null -FilePath $Path -ExpectHex $ExpectedSha256 -HelloFlags $rootfsFlags
    }
    if ($null -ne $provisionHashBytes) {
        Send-SingleStage -Stream $stream -StageName 'PROVISION' -DataBytes $provisionHashBytes -FilePath '' -ExpectHex ''
        [Array]::Clear($provisionHashBytes, 0, $provisionHashBytes.Length)
        Write-Output "[PROVISION] Salted password hash transferred and scrubbed locally."
    }
    Write-Output "Transfer sequence completed successfully. Tablet will extract and switch_root in RAM."
} finally {
    if ($sp.IsOpen) {
        $sp.Close()
    }
    $sp.Dispose()
}
