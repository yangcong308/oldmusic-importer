#!/bin/bash
# GitHub Actions：编 armv7 / 部署目标 iOS 6.1 的 oldmusicimport，并打成 deb
# 已验证能链接成功的组合：clang + SDK 9.3 的 .tbd + compat.h（替掉被丢弃的 strcmp）
# trigger: 2026-12-26 retry-1

set -uo pipefail
