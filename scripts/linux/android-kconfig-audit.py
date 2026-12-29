#!/usr/bin/env python3
"""Verify experimental ARM64 Waydroid kernel prerequisites, not Android runtime."""
import argparse
from pathlib import Path
import sys
from kconfig_audit import parse_kconfig
p=argparse.ArgumentParser();p.add_argument("config",type=Path);a=p.parse_args()
v=parse_kconfig(a.config.read_text())
builtin='ANDROID_BINDER_IPC ANDROID_BINDERFS MEMFD_CREATE NAMESPACES USER_NS PID_NS NET_NS IPC_NS UTS_NS CGROUPS CGROUP_PIDS MEMCG CGROUP_BPF CGROUP_DEVICE CGROUP_FREEZER SECCOMP TMPFS TMPFS_POSIX_ACL BLK_DEV_LOOP EXT4_FS DRM_MSM NETFILTER SECURITY SECURITYFS SECURITY_APPARMOR'.split()
enabled='BRIDGE VETH OVERLAY_FS NF_CONNTRACK NF_NAT NF_TABLES NF_TABLES_INET NF_TABLES_IPV4 NF_TABLES_IPV6 NFT_CT NFT_NAT NFT_MASQ NFT_REJECT NFT_COMPAT EROFS_FS EROFS_FS_XATTR EROFS_FS_POSIX_ACL EROFS_FS_SECURITY EROFS_FS_ZIP'.split()
bad=[];n=0
for key in builtin+enabled:
 value=v.get('CONFIG_'+key,'unset');ok=value=='y' if key in builtin else value in ('y','m')
 print(f'CONFIG_{key}={value} {"PASS" if ok else "FAIL"}');n+=1
 if not ok:bad.append(key)
for key,expected in (('ANDROID_BINDER_DEVICES','"binder,hwbinder,vndbinder"'),('LOCALVERSION','"-cyberdeck-tbx304l-gapps-exp"'),('ANDROID_BINDER_IPC_RUST','n'),('LOCALVERSION_AUTO','n')):
 value=v.get('CONFIG_'+key,'n' if key=='ANDROID_BINDER_IPC_RUST' else 'unset');ok=value==expected
 print(f'CONFIG_{key}={value} {"PASS" if ok else "FAIL"}');n+=1
 if not ok:bad.append(key)
lsm=v.get('CONFIG_LSM','unset');ok='apparmor' in lsm.strip('"').split(',');n+=1
print(f'CONFIG_LSM={lsm} {"PASS" if ok else "FAIL"}')
if not ok:bad.append('LSM')
if bad:
 print('FAIL:',','.join(bad));sys.exit(1)
print(f'PASS: {n} selected configuration checks; actual Android runtime NOT PROVEN')
