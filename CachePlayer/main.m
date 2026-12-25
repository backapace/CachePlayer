#import <UIKit/UIKit.h>
#import <AVKit/AVKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <unistd.h>
#import <errno.h>

// 本地 HTTP 服务：向 AVPlayer 提供播放列表、密钥和加密分片。
// 请求只能查找预先注册的随机路由，不会直接转换为磁盘路径。
#pragma mark - 本地 HTTP 服务
@interface LocalServer : NSObject
// 监听 socket：只负责接收新连接，与 accept 返回的单个连接描述符不同。
@property int listener;
@property uint16_t port;
// 路由值为 NSData（改写后的播放列表）或 NSURL（磁盘文件）。
@property NSDictionary<NSString *, id> *routes;
- (BOOL)start;
@end
@implementation LocalServer
// send 可能只发送部分数据；循环发送，并重试被信号中断的调用。
static BOOL SendBytes(int fd, const void *bytes, size_t length) {
    const char *p = bytes;
    while (length) {
        ssize_t n = send(fd, p, length, 0);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            return NO;
        p += n;
        length -= n;
    }
    return YES;
}
// 仅监听本机回环地址，端口由系统分配，避免与其他服务冲突。
- (BOOL)start {
    // 创建 IPv4 TCP socket；此时尚未绑定地址，也没有解析 HTTP。
    self.listener = socket(AF_INET, SOCK_STREAM, 0);
    if (self.listener < 0)
        return NO;
    struct sockaddr_in address = {0};
    address.sin_len = sizeof(address);
    address.sin_family = AF_INET;
    // INADDR_LOOPBACK 即 127.0.0.1；htonl 将地址转换为网络字节序。
    // bind 到回环地址后，系统只接收本机发起的连接，无需在 accept 循环中
    // 再判断请求是否来自外部网络；服务不监听手机的 Wi-Fi 或蜂窝接口。
    // 手机访问 127.0.0.1 指向手机自身，电脑访问它则指向电脑自身。
    // 因此电脑访问“手机 Wi-Fi IP:端口”也无法连接此监听 socket。
    // 注意：本机连接不等于本 App 连接。这里没有验证调用方身份，随机路由
    // 也不是严格的身份认证；回环绑定仅限制网络可达范围。
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    // 端口 0 表示让系统分配可用端口，随后用 getsockname 取回实际端口。
    address.sin_port = 0;
    // bind 指定监听地址，listen 开始接受连接；16 为待接收连接队列的参数，
    // 不是“最多播放 16 个视频”或应用层并发任务上限。
    if (bind(self.listener, (struct sockaddr *)&address, sizeof(address)) ||
        listen(self.listener, 16)) {
        close(self.listener);
        return NO;
    }
    socklen_t length = sizeof(address);
    getsockname(self.listener, (struct sockaddr *)&address, &length);
    // 将网络字节序端口转回主机字节序，用于构造播放器的本地 URL。
    self.port = ntohs(address.sin_port);
    // 外层异步任务负责接收连接，使 start 能返回，不阻塞主线程。
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        // 等价于 while (YES)。accept 在没有连接时阻塞等待，因此不会忙轮询。
        for (;;) {
            // accept 接收的是 TCP 连接，本身不识别 HTTP。
            // listener 继续监听；返回的 client 专门用于本次连接的数据收发。
            // 两个 NULL 表示无需取回对端地址信息。
            int client = accept(self.listener, NULL, NULL);
            // 当前简化实现遇到错误就退出循环；包括 EINTR 在内的可重试错误
            // 也未单独处理。若完善服务生命周期，应区分重试和终止条件。
            if (client < 0)
                break;
            // 每个连接交给独立的后台任务处理，外层立即继续 accept。
            // 多个连接可并发响应；线程由 GCD 调度，并非每次手动创建新线程。
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                // 在本次请求结束时及时释放临时 Objective-C 对象。
                @autoreleasepool {
                    // 到这里才读取并解析 HTTP，查找路由，再发送文件内容。
                    [self serve:client];
                    // 响应使用 Connection: close，一次请求结束后关闭 client。
                    // 此操作不关闭 listener，后续请求仍可建立新连接。
                    close(client);
                }
            });
        }
    });
    return YES;
}
// 每个连接处理一次请求后关闭；支持 GET、HEAD 和单个字节范围。
// fd 是 accept 返回的已连接 socket；本方法同步处理一次请求。
// 文件句柄在这里释放，socket 则由调用方在方法返回后 close。
- (void)serve:(int)fd {
    // 对端提前断开时，让 send 返回错误，避免 SIGPIPE 信号终止进程。
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    // 限制阻塞收发的等待时间；这不是整个请求的总耗时上限。
    struct timeval timeout = {10, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    // 限制请求头读取量和等待时间，避免连接无限占用工作线程。
    NSMutableData *input = [NSMutableData data];
    NSString *request = nil;
    // TCP 是字节流，一次 recv 不保证读到完整请求头，需要累积数据。
    // 这里以 16 KiB 为继续读取的门槛；当前版本未严格拒绝超长或不完整头。
    while (input.length < 16384) {
        char buffer[2048];
        ssize_t n = recv(fd, buffer, sizeof(buffer), 0);
        // 0 表示对端关闭；负值表示超时或其他错误，交由调用方关闭连接。
        if (n <= 0)
            return;
        [input appendBytes:buffer length:n];
        request = [[NSString alloc] initWithData:input encoding:NSUTF8StringEncoding];
        // HTTP 用空行（CRLF + CRLF）标记头部结束。
        if ([request containsString:@"\r\n\r\n"])
            break;
    }
    // 请求行示例：GET /视频UUID/0.key HTTP/1.1。
    // 这个简化解析器只服务本地播放器，不是通用 HTTP 服务器。
    NSArray *lines = [request componentsSeparatedByString:@"\r\n"];
    NSArray *first = [lines.firstObject componentsSeparatedByString:@" "];
    if (first.count < 3)
        return;
    // HEAD 返回与 GET 对应的响应头，但不发送响应体。
    BOOL head = [first[0] isEqual:@"HEAD"];
    // 按完整请求路径查字典，不将用户输入拼接为文件系统路径。
    id value = self.routes[first[1]];
    NSInteger status = 200;
    NSString *reason = @"OK";
    // 405：方法不支持；404：路由不存在（例如缓存资源缺失）。
    if (!head && ![first[0] isEqual:@"GET"]) {
        status = 405;
        reason = @"Method Not Allowed";
        value = nil;
    } else if (!value) {
        status = 404;
        reason = @"Not Found";
    }
    // NSData 保存内存中改写的 m3u8；NSURL 指向磁盘上的 key 或 ts。
    // 密钥按原始二进制字节返回，既不转成 Base64，也不在这里解密视频。
    NSData *data = [value isKindOfClass:NSData.class] ? value : nil;
    NSFileHandle *file = [value isKindOfClass:NSURL.class]
                             ? [NSFileHandle fileHandleForReadingFromURL:value error:nil]
                             : nil;
    unsigned long long size = data ? data.length : 0;
    if (file) {
        NSNumber *number;
        [(NSURL *)value getResourceValue:&number forKey:NSURLFileSizeKey error:nil];
        size = number.unsignedLongLongValue;
    }
    // 已注册的文件也可能被删除或无法打开，此时同样返回 404。
    if (value && !data && !file) {
        status = 404;
        reason = @"Not Found";
    }
    // Range 支持 bytes=start-end、bytes=start- 和 bytes=-suffix。
    // start/end 均为包含端点的偏移量；默认覆盖整个文件。
    unsigned long long start = 0, end = size ? size - 1 : 0;
    BOOL partial = NO;
    for (NSString *line in lines) {
        if (status != 200 || ![[line lowercaseString] hasPrefix:@"range:"])
            continue;
        NSString *range = [[line substringFromIndex:6]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        // 只接受一个连续范围；不实现逗号分隔的多范围响应。
        NSRegularExpression *regex =
            [NSRegularExpression regularExpressionWithPattern:@"^bytes=([0-9]*)-([0-9]*)$"
                                                      options:0
                                                        error:nil];
        NSTextCheckingResult *match = [regex firstMatchInString:range
                                                        options:0
                                                          range:NSMakeRange(0, range.length)];
        // 当前实现将不支持的 Range 语法和空资源范围请求统一返回 416。
        if (!match || !size) {
            status = 416;
            reason = @"Range Not Satisfiable";
            break;
        }
        NSString *a = [range substringWithRange:[match rangeAtIndex:1]],
                 *b = [range substringWithRange:[match rangeAtIndex:2]];
        if (!a.length && !b.length) {
            status = 416;
            reason = @"Range Not Satisfiable";
            break;
        }
        // bytes=-500 表示最后 500 字节，超过文件长度则返回整个文件。
        if (!a.length) {
            unsigned long long suffix = strtoull(b.UTF8String, NULL, 10);
            start = suffix >= size ? 0 : size - suffix;
        } else {
            // bytes=100-199 表示第 100 到 199 字节；bytes=100- 表示直到末尾。
            // 显式终点超过文件长度时截到末尾，起点越界则在下面拒绝。
            start = strtoull(a.UTF8String, NULL, 10);
            if (b.length)
                end = MIN(end, strtoull(b.UTF8String, NULL, 10));
        }
        if (start >= size || end < start) {
            status = 416;
            reason = @"Range Not Satisfiable";
            break;
        }
        partial = YES;
    }
    // 有效范围请求返回 206，完整资源返回 200；错误响应不附带正文。
    if (partial && status == 200) {
        status = 206;
        reason = @"Partial Content";
    }
    unsigned long long count = (status == 200 || status == 206) ? (size ? end - start + 1 : 0) : 0;
    // 声明资源类型，帮助播放器识别播放列表、TS 和二进制密钥。
    NSString *mime =
        data ? @"application/vnd.apple.mpegurl"
             : ([[(NSURL *)value pathExtension] isEqual:@"ts"] ? @"video/mp2t"
                                                               : @"application/octet-stream");
    // Content-Length 是本次响应体长度，不一定是文件总长度。
    // Connection: close 表示响应完成后关闭连接，不复用此 TCP 连接。
    NSMutableString *header =
        [NSMutableString stringWithFormat:@"HTTP/1.1 %ld %@\r\nContent-Type: %@\r\nContent-Length: "
                                          @"%llu\r\nAccept-Ranges: bytes\r\nConnection: close\r\n",
                                          (long)status, reason, mime, count];
    // 206 告知实际返回的范围和总长度；416 告知资源总长度。
    if (status == 206)
        [header appendFormat:@"Content-Range: bytes %llu-%llu/%llu\r\n", start, end, size];
    if (status == 416)
        [header appendFormat:@"Content-Range: bytes */%llu\r\n", size];
    // 追加空行，分隔 HTTP 头部和二进制响应体。
    [header appendString:@"\r\n"];
    NSData *h = [header dataUsingEncoding:NSUTF8StringEncoding];
    // 先完整发送响应头；HEAD、空正文或头部发送失败时不再发送正文。
    // SendBytes 内部会处理单次 send 只写出部分字节的情况。
    if (SendBytes(fd, h.bytes, h.length) && !head && count) {
        // 内存播放列表可以直接按偏移发送；磁盘文件则定位后逐块读取。
        if (data)
            SendBytes(fd, (const char *)data.bytes + start, (size_t)count);
        else {
            // 分片按 64 KiB 分块发送，避免一次加载整个视频到内存。
            @try {
                [file seekToFileOffset:start];
                while (count) {
                    NSData *chunk = [file readDataOfLength:(NSUInteger)MIN(count, 65536)];
                    // EOF 或网络发送失败时停止；提前中断会使正文短于声明长度。
                    if (!chunk.length || !SendBytes(fd, chunk.bytes, chunk.length))
                        break;
                    count -= chunk.length;
                }
            } @catch (NSException *exception) { /* 连接关闭后，由播放器报告响应中断。 */
            }
        }
    }
    // 释放磁盘资源；data 路径下 file 为 nil，向 nil 发消息无副作用。
    [file closeFile];
}
@end

#pragma mark - 缓存列表与播放

@interface LibraryController : UITableViewController <UIDocumentPickerDelegate>
@property NSArray<NSDictionary *> *videos;
@property LocalServer *server;
@property AVPlayer *player;
@property AVPlayerItem *observedItem;
@property BOOL importing;
@property BOOL updatingLibrary;
@end
@implementation LibraryController
// 导入副本统一保存在 App 的 Documents/nice_cache 中。
- (NSURL *)libraryURL {
    return [[[NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory
                                                  inDomains:NSUserDomainMask] firstObject]
        URLByAppendingPathComponent:@"nice_cache"
                        isDirectory:YES];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"缓存视频";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"导入文件夹"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(importFolder)];
    self.server = [LocalServer new];
    if (![self.server start])
        [self message:@"无法启动本地播放服务，请重新打开 App。"];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(playbackFailed:)
                                               name:AVPlayerItemFailedToPlayToEndTimeNotification
                                             object:nil];
    [self reloadLibrary];
}
- (void)message:(NSString *)text {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"缓存播放器"
                                            message:text
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    UIViewController *presenter = self;
    while (presenter.presentedViewController)
        presenter = presenter.presentedViewController;
    [presenter presentViewController:alert animated:YES completion:nil];
}
- (void)playbackFailed:(NSNotification *)note {
    [self message:@"播放中断。缓存可能缺失、密钥不匹配，或视频编码不受系统支持。"];
}
- (void)importFolder {
    if (self.importing || self.updatingLibrary)
        return;
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[ UTTypeFolder ]
                                                                    asCopy:NO];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
// 文件提供方的目录需要安全作用域访问，并协调读取后复制到沙盒。
- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *source = urls.firstObject;
    if (!source)
        return;
    self.importing = YES;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    self.title = @"正在导入…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL access = [source startAccessingSecurityScopedResource];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *dest = [[self libraryURL] URLByAppendingPathComponent:NSUUID.UUID.UUIDString
                                                         isDirectory:YES];
        NSError *error;
        [fm createDirectoryAtURL:[self libraryURL]
            withIntermediateDirectories:YES
                             attributes:nil
                                  error:&error];
        if (!error) {
            NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
            __block NSError *copyError;
            [coordinator coordinateReadingItemAtURL:source
                                            options:NSFileCoordinatorReadingWithoutChanges
                                              error:&error
                                         byAccessor:^(NSURL *newURL) {
                                             [fm copyItemAtURL:newURL toURL:dest error:&copyError];
                                         }];
            if (!error)
                error = copyError;
        }
        if (access)
            [source stopAccessingSecurityScopedResource];
        if (error)
            [fm removeItemAtURL:dest error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.importing = NO;
            self.navigationItem.rightBarButtonItem.enabled = YES;
            [self reloadLibrary];
            if (error)
                [self message:error.localizedDescription];
        });
    });
}
// 在后台扫描文件并构建新路由，完成后在主线程整体替换列表。
- (void)reloadLibrary {
    self.updatingLibrary = YES;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    self.title = @"扫描缓存…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableArray *videos = [NSMutableArray array];
        NSMutableDictionary *routes = [NSMutableDictionary dictionary];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSDirectoryEnumerator *enumerator =
            [fm enumeratorAtURL:[self libraryURL]
                includingPropertiesForKeys:nil
                                   options:NSDirectoryEnumerationSkipsHiddenFiles
                              errorHandler:nil];
        for (NSURL *playlist in enumerator) {
            if (![playlist.pathExtension.lowercaseString isEqual:@"m3u8"])
                continue;
            NSString *text = [NSString stringWithContentsOfURL:playlist
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];
            if (!text)
                continue;
            NSURL *folder = playlist.URLByDeletingLastPathComponent;
            // 仅在当前视频目录内按文件名匹配；重名资源视为歧义。
            NSMutableDictionary<NSString *, NSMutableArray<NSURL *> *> *files =
                [NSMutableDictionary dictionary];
            for (NSURL *file in [fm enumeratorAtURL:folder
                         includingPropertiesForKeys:@[ NSURLIsRegularFileKey ]
                                            options:NSDirectoryEnumerationSkipsHiddenFiles
                                       errorHandler:nil]) {
                NSNumber *regular;
                [file getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil];
                if (!regular.boolValue)
                    continue;
                if (!files[file.lastPathComponent])
                    files[file.lastPathComponent] = [NSMutableArray array];
                [files[file.lastPathComponent] addObject:file];
            }
            NSString *identifier = NSUUID.UUID.UUIDString;
            __block NSUInteger missing = 0, segments = 0, counter = 0;
            // 缺失资源不注册路由，播放器请求时会收到 404。
            NSString * (^map)(NSString *) = ^NSString *(NSString *reference) {
                NSString *name = [NSURL URLWithString:reference].lastPathComponent;
                NSArray *matches = name ? files[name] : nil;
                NSString *route =
                    [NSString stringWithFormat:@"/%@/%lu.%@", identifier, (unsigned long)counter++,
                                               name.pathExtension ?: @"bin"];
                if (matches.count == 1)
                    routes[route] = matches.firstObject;
                else
                    missing++;
                return route;
            };
            NSMutableArray *rewritten = [NSMutableArray array];
            NSRegularExpression *uriRegex =
                [NSRegularExpression regularExpressionWithPattern:@"URI=\"([^\"]+)\""
                                                          options:0
                                                            error:nil];
            BOOL unsupported = NO;
            // 只改写资源 URI，保留顺序、MEDIA-SEQUENCE 和 IV。
            // AVPlayer 根据这些参数使用本地密钥完成 AES-128 解密。
            for (NSString *raw in
                 [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
                NSString *line =
                    [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if ([line hasPrefix:@"#EXT-X-STREAM-INF"] || [line hasPrefix:@"#EXT-X-BYTERANGE"] ||
                    [line hasPrefix:@"#EXT-X-MAP"])
                    unsupported = YES;
                if ([line hasPrefix:@"#EXT-X-KEY:"] && ![line containsString:@"METHOD=AES-128"] &&
                    ![line containsString:@"METHOD=NONE"])
                    unsupported = YES;
                if (line.length && ![line hasPrefix:@"#"]) {
                    segments++;
                    line = map(line);
                } else if ([line hasPrefix:@"#EXT-X-KEY:"]) {
                    NSTextCheckingResult *match =
                        [uriRegex firstMatchInString:line
                                             options:0
                                               range:NSMakeRange(0, line.length)];
                    if (match) {
                        NSRange range = [match rangeAtIndex:1];
                        line = [line
                            stringByReplacingCharactersInRange:range
                                                    withString:map([line
                                                                   substringWithRange:range])];
                    }
                }
                [rewritten addObject:line];
            }
            NSString *route = [NSString stringWithFormat:@"/%@/index.m3u8", identifier];
            routes[route] =
                [[rewritten componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
            [videos addObject:@{
                @"name" : folder.lastPathComponent,
                @"folder" : folder,
                @"route" : route,
                @"missing" : @(missing),
                @"segments" : @(segments),
                @"unsupported" : @(unsupported)
            }];
        }
        [videos sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] compare:b[@"name"]];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.server.routes = routes.copy;
            self.videos = videos.copy;
            self.updatingLibrary = NO;
            self.navigationItem.rightBarButtonItem.enabled = YES;
            self.title =
                [NSString stringWithFormat:@"缓存视频（%lu）", (unsigned long)videos.count];
            [self.tableView reloadData];
            UILabel *empty = [UILabel new];
            empty.text = @"点击“导入文件夹”选择 nice_cache";
            empty.textAlignment = NSTextAlignmentCenter;
            empty.font = [UIFont systemFontOfSize:15];
            self.tableView.backgroundView = videos.count ? nil : empty;
        });
    });
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.videos.count;
}
- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                   reuseIdentifier:nil];
    NSDictionary *video = self.videos[indexPath.row];
    cell.textLabel.text = video[@"name"];
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    cell.detailTextLabel.text = [NSString
        stringWithFormat:@"%@ 个分片 · 缺失/歧义资源 %@%@", video[@"segments"], video[@"missing"],
                         [video[@"unsupported"] boolValue] ? @" · 不支持的播放列表" : @""];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
// 左滑只展示按钮，点击后才删除；刷新期间禁止重复操作。
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.importing || self.updatingLibrary || indexPath.row >= self.videos.count)
        return nil;
    NSDictionary *video = self.videos[indexPath.row];
    UIContextualAction *deleteAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action, UIView *view,
                                    void (^completion)(BOOL)) {
                              if (self.importing || self.updatingLibrary) {
                                  completion(NO);
                                  return;
                              }
                              NSURL *folder = video[@"folder"];
                              // 解析符号链接后检查边界，确保删除目标位于缓存根目录内。
                              NSString *rootPath =
                                  [self libraryURL].URLByResolvingSymlinksInPath.path;
                              NSString *folderPath = folder.URLByResolvingSymlinksInPath.path;
                              if (!folder ||
                                  ![folderPath hasPrefix:[rootPath stringByAppendingString:@"/"]]) {
                                  completion(NO);
                                  [self message:@"无法删除：缓存目录无效。"];
                                  return;
                              }
                              self.updatingLibrary = YES;
                              self.navigationItem.rightBarButtonItem.enabled = NO;
                              self.title = @"正在删除…";
                              [self.player pause];
                              // 删除 App 内的导入副本；原始导入目录不受影响。
                              dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                                  NSError *error = nil;
                                  BOOL removed =
                                      [NSFileManager.defaultManager removeItemAtURL:folder
                                                                              error:&error];
                                  dispatch_async(dispatch_get_main_queue(), ^{
                                      completion(removed);
                                      [self reloadLibrary];
                                      if (!removed)
                                          [self message:error.localizedDescription
                                                            ?: @"删除失败，请重试。"];
                                  });
                              });
                          }];
    UISwipeActionsConfiguration *configuration =
        [UISwipeActionsConfiguration configurationWithActions:@[ deleteAction ]];
    configuration.performsFirstActionWithFullSwipe = NO;
    return configuration;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.importing || self.updatingLibrary)
        return;
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *video = self.videos[indexPath.row];
    if ([video[@"unsupported"] boolValue] || ![video[@"segments"] integerValue]) {
        [self message:@"此版本仅支持 TS 媒体播放列表和 "
                      @"AES-128，不支持主播放列表、字节范围或其他加密方式。"];
        return;
    }
    // 交给系统播放器读取回环 HTTP 地址，应用不自行解密分片。
    void (^play)(void) = ^{
        NSURL *url =
            [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%u%@",
                                                            self.server.port, video[@"route"]]];
        if (self.observedItem) {
            [self.observedItem removeObserver:self forKeyPath:@"status"];
            self.observedItem = nil;
        }
        AVPlayerViewController *vc = [AVPlayerViewController new];
        self.player = [AVPlayer playerWithURL:url];
        vc.player = self.player;
        self.observedItem = self.player.currentItem;
        [self.observedItem addObserver:self
                            forKeyPath:@"status"
                               options:NSKeyValueObservingOptionNew
                               context:NULL];
        [self presentViewController:vc
                           animated:YES
                         completion:^{
                             [vc.player play];
                         }];
    };
    play();
    return;
    if ([video[@"missing"] integerValue]) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"缓存不完整"
                             message:
                                 @"缺失分片或密钥可能导致无法播放或中途停止。是否尝试播放已有部分？"
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"尝试播放"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    play();
                                                }]];
        [self presentViewController:alert animated:YES completion:nil];
    } else
        play();
}
- (void)dealloc {
    if (_observedItem)
        [_observedItem removeObserver:self forKeyPath:@"status"];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
// 监听首次加载结果；状态确定后移除观察，避免重复提示。
- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context {
    AVPlayerItem *item = object;
    if (item.status == AVPlayerItemStatusFailed)
        dispatch_async(dispatch_get_main_queue(), ^{
            [self message:item.error.localizedDescription ?: @"视频无法播放"];
        });
    if (item.status != AVPlayerItemStatusUnknown) {
        [item removeObserver:self forKeyPath:@"status"];
        self.observedItem = nil;
    }
}
@end
#pragma mark - 应用入口

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property UIWindow *window;
@end
@implementation AppDelegate
- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)options {
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController =
        [[UINavigationController alloc] initWithRootViewController:[LibraryController new]];
    [self.window makeKeyAndVisible];
    return YES;
}
@end
int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class));
    }
}
