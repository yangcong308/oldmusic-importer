# OldMusic Importer

把 MP3 真正登记进 iOS 6 原生「音乐」App 的命令行工具（iPhone 4S / iOS 6.1.3 / armv7）。

## 它做什么

1. 把 mp3 复制到 `/var/mobile/Media/iTunes_Control/Music/Fxx/<4字符>.mp3`（不覆盖任何已有文件）
2. 调用系统私有框架 `MediaLibrary.framework` 的 `MLMediaLibrary`，由系统自己写媒体库
3. 导入前后各查一次 `MediaLibrary.sqlitedb` 的条目数，用数字证明是否登记成功

**不手改数据库、不删库、不杀媒体服务。**

## 产物（CI 提交回 dist/）

- `dist/oldmusicimport.deb` — 可安装包
- `dist/oldmusicimport.deb.sha256` — 校验值
- `dist/status.txt` — 本次构建状态（OK / FAIL 及原因）
- `dist/build.log` — 完整编译日志

## 安装与使用（iPhone 4S）

```bash
scp oldmusicimport.deb root@192.168.0.112:/tmp/
ssh root@192.168.0.112 "dpkg -i /tmp/oldmusicimport.deb"
ssh root@192.168.0.112 "ldid -S /usr/bin/oldmusicimport"        # 未签名时补签
ssh root@192.168.0.112 "oldmusicimport --probe"                 # 先探测，不改任何东西
ssh root@192.168.0.112 "oldmusicimport '/var/mobile/Media/Music/fumo_claude娘_续写2分钟.mp3'"
```

`--status` 只读打印当前媒体库条目数。

## 构建

推送到 `main` 自动触发 GitHub Actions（macOS runner + theos/sdks 的 iPhoneOS6.1.sdk），产物回提交到 `dist/`。
