# Publish the Phase17 source candidate safely (Windows)

Source-only, not a tablet boot image. Download the ZIP, cumulative patch, source manifest, and checksums to a new folder. Keep existing tablet development checkout untouched.

```powershell
$manifest = Get-Content .\CyberspaceOS-Phase17-source-manifest.json -Raw | ConvertFrom-Json
if ((Get-FileHash .\CyberspaceOS-Phase17.patch -Algorithm SHA256).Hash.ToLower() -ne $manifest.patch_sha256) { throw 'Patch checksum mismatch' }
if ((Get-FileHash .\CyberspaceOS-Phase17-source.zip -Algorithm SHA256).Hash.ToLower() -ne $manifest.source_zip_sha256) { throw 'Source archive checksum mismatch' }
$patch = (Resolve-Path .\CyberspaceOS-Phase17.patch).Path
git clone https://github.com/Hardik-droid/CyberdecOS.git CyberspaceOS-Phase17
if ($LASTEXITCODE -ne 0) { throw 'Git clone failed' }
Set-Location CyberspaceOS-Phase17
$base = 'c4d4a90b8db99754f8a363d5de2496acd54904b7'
$branch = 'phase17-experimental-gapps-20261229'
git cat-file -e "$base^{commit}"
if ($LASTEXITCODE -ne 0) { throw 'Exact base commit unavailable' }
$remote = git ls-remote --heads origin "refs/heads/$branch"
if ($LASTEXITCODE -ne 0) { throw 'Unable to check remote branch' }
if ($remote) { throw 'Branch already exists; choose a unique reviewed branch, no overwrite.' }
git switch -c $branch $base
if ($LASTEXITCODE -ne 0) { throw 'Branch creation failed' }
git am $patch
if ($LASTEXITCODE -ne 0) { throw 'Patch did not apply; stop, do not force' }
$tree = (git rev-parse "HEAD^{tree}").Trim()
if ($tree -ne $manifest.source_tree) { throw 'Exact source tree mismatch; stop' }
git status --short
git log -1 --oneline
```

After SHA and source tree match and authenticated repository write access is available, publish only a new branch:

```powershell
git push -u origin "HEAD:refs/heads/$branch"
if ($LASTEXITCODE -ne 0) { throw 'GitHub push unsuccessful; retain local source safely' }
```

Never force push, overwrite main or reuse an occupied remote branch. Connected integration write returned HTTP 403; no push was verified. Normal Git client sign-in may provide authorized write access. Git commit IDs can change with patch committer timestamps; exact tree is authoritative. Build and bind all five ARM64 executables to that exact committed source; use separate sealed kernel artifact and manually dispatched experimental rootfs workflow. Rootfs-only does not mean matched or bootable. See [phase-17](phase-17.md). Preserve p14b-b07 rollback, no flash.
