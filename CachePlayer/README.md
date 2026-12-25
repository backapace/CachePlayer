# iPhone 缓存播放器

Objective-C、UIKit、AVKit，无第三方依赖。最低 iOS 15。

## 在 iPhone 上运行

1. 用 Xcode 打开 `CachePlayer.xcodeproj`。
2. 选择 CachePlayer target，在 Signing & Capabilities 选择自己的开发团队，将 Bundle Identifier 改成唯一值。
3. 连接 iPhone，选择设备并运行。按手机提示启用开发者模式或信任开发证书。
4. 将整个 `nice_cache` 文件夹传到手机“文件”App 可访问的位置（例如 iCloud Drive）。保留所有子文件夹、m3u8、ts 和 key 文件。
5. 打开 App，点击“导入文件夹”，选择 `nice_cache`，等待复制和扫描完成，点击视频播放。
6. 向左滑动视频列表项，点击“删除”，删除该视频在 App 内的整个缓存子目录并刷新列表。导入前的源文件不受影响；完整左滑不会直接触发删除。

也可通过 Finder 文件共享，将 `nice_cache` 放入本 App Documents，随后重新启动 App。每次文件夹导入会创建独立副本，需要对应的可用存储空间，重复导入会重复占用空间。不要导入包含本 App Documents 的上层目录。

## 行为与限制

- 视频标题使用缓存目录名；缓存里未发现可直接使用的标题索引。
- 每份媒体播放列表在自己的目录树内按资源文件名寻找唯一匹配。找不到或同名匹配多于一个均标为缺失/歧义，不猜测对应资源。
- 重写播放列表仅存在于内存，不改动导入源文件。保留 KEY、IV、MEDIA-SEQUENCE、EXTINF 和分片顺序。
- 内置 HTTP 服务仅绑定 127.0.0.1，使用系统分配的端口与随机资源路径，支持 GET、HEAD、单字节范围请求。分片按块读取。
- AVPlayer 负责 HLS 和 AES-128 解密。不会访问原播放列表中的分片/密钥远程 URL，也不会下载缺失部分。
- 支持普通 TS 媒体播放列表及 AES-128/NONE；不支持主播放列表、BYTERANGE、fMP4 MAP、SAMPLE-AES、DRM。
- 缺失资源时允许确认后尝试播放，但不会跳过缺片或承诺能播放已有部分。资源存在不代表内容、密钥或编码一定有效。
- 当前版本用于前台播放；未实现后台服务恢复、缩略图、下载补齐。

## 验证

已通过 Xcode iPhone Simulator Debug 编译（arm64、x86_64），未进行 iPhone 真机播放验证。实际播放效果需导入缓存后确认。

```sh
xcodebuild -project CachePlayer.xcodeproj -scheme CachePlayer -sdk iphonesimulator -configuration Debug -derivedDataPath /tmp/CachePlayerBuild CODE_SIGNING_ALLOWED=NO build
```
