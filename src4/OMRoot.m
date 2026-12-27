#import "OMApp.h"

#import <sys/mount.h>
#import <unistd.h>
#import <sys/utsname.h>
#import <string.h>

static NSString *OMVersionString(void)
{
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSString *v = [info objectForKey:@"CFBundleShortVersionString"];
    NSString *b = [info objectForKey:@"CFBundleVersion"];
    return [NSString stringWithFormat:@"%@ (%@)", v ? v : @"?", b ? b : @"?"];
}

static unsigned long long OMFreeBytes(NSString *path)
{
    struct statfs st;
    if (statfs([path fileSystemRepresentation], &st) != 0) {
        return 0;
    }
    return (unsigned long long)st.f_bavail * (unsigned long long)st.f_bsize;
}

static BOOL OMDirWritable(NSString *dir)
{
    return access([dir fileSystemRepresentation], W_OK) == 0;
}

/* 状态页行构造：用函数而不用宏。
 * 原因：预处理宏的参数在方括号 [] 内部时不会被保护，
 * `[NSString stringWithFormat:@"%@/%@", a, b]` 里的逗号会把一个宏参数切断，
 * 导致 “too many arguments provided to function-like macro invocation”。
 * 换成普通函数调用后，括号内的消息发送逗号由编译器正常解析。
 */
static void OMAddRow(NSMutableArray *rows, NSString *key, NSString *value)
{
    [rows addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                     (value ? value : @""), @"v",
                     (key ? key : @""), @"k", nil]];
}

/* ===================== 应用代理 ===================== */

@implementation OMAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions
{
    OMLog(@"app: didFinishLaunchingWithOptions");
    _window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    OMLog(@"app: window 创建 %@ frame=%@", _window, NSStringFromCGRect(_window.frame));

    OMRootViewController *root = [[OMRootViewController alloc] initWithStyle:UITableViewStyleGrouped];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    [root release];
    nav.navigationBar.barStyle = UIBarStyleBlack;

    _window.rootViewController = nav;
    [_window makeKeyAndVisible];
    OMLog(@"app: makeKeyAndVisible 完成 nav=%@", nav);
    [nav release];

    OMLog(@"app: 初始化结束");
    return YES;
}

- (void)applicationDidEnterBackground:(UIApplication *)application
{
    OMLog(@"app: 进入后台");
}

- (void)applicationWillTerminate:(UIApplication *)application
{
    OMLog(@"app: 即将终止");
}

- (void)dealloc
{
    [_window release];
    [super dealloc];
}

@end

/* ===================== 主菜单 ===================== */

@implementation OMRootViewController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"OldMusic 4";
    OMLog(@"ui: 主菜单加载, 版本=%@", OMVersionString());
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return 6;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    return @"功能";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return [NSString stringWithFormat:@"版本 %@ · 导入仅复制文件，不登记系统音乐库", OMVersionString()];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    static NSString *cid = @"rootcell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (cell == nil) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid] autorelease];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    NSArray *titles = [NSArray arrayWithObjects:@"音乐导入", @"文件选择", @"导入记录", @"设置", @"运行日志", @"当前状态", nil];
    cell.textLabel.text = [titles objectAtIndex:indexPath.row];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSInteger row = indexPath.row;
    UIViewController *vc = nil;

    if (row == 0) {
        vc = [[OMImportViewController alloc] initWithSourcePath:nil];
    } else if (row == 1) {
        vc = [[OMBrowserViewController alloc] initWithPath:@"/var/mobile/Media" directoryMode:NO delegate:self];
    } else if (row == 2) {
        vc = [[OMRecordsViewController alloc] initWithStyle:UITableViewStylePlain];
    } else if (row == 3) {
        vc = [[OMSettingsViewController alloc] initWithStyle:UITableViewStyleGrouped];
    } else if (row == 4) {
        vc = [[OMLogsViewController alloc] initWithStyle:UITableViewStylePlain];
    } else if (row == 5) {
        vc = [[OMStatusViewController alloc] initWithStyle:UITableViewStyleGrouped];
    }

    if (vc) {
        [self.navigationController pushViewController:vc animated:YES];
        [vc release];
    }
}

@end

/* ===================== 根菜单作为浏览回调：选中文件后进入导入页 ===================== */

@interface OMRootViewController (Picker) <OMPathPickerDelegate>
@end

@implementation OMRootViewController (Picker)

- (void)browser:(OMBrowserViewController *)b didPickPath:(NSString *)path isDirectory:(BOOL)isDir
{
    if (isDir) {
        return;
    }
    OMLog(@"ui: 从浏览页选中文件 %@", path);
    OMImportViewController *vc = [[OMImportViewController alloc] initWithSourcePath:path];
    [self.navigationController pushViewController:vc animated:YES];
    [vc release];
}

@end

/* ===================== 导入记录 ===================== */

@implementation OMRecordsViewController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"导入记录";
    _rows = [[OMRecord all] retain];
    OMLog(@"ui: 记录页加载 %lu 条", (unsigned long)[_rows count]);
    self.navigationItem.rightBarButtonItem =
        [[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                       target:self action:@selector(reload)] autorelease];
}

- (void)reload
{
    [_rows release];
    _rows = [[OMRecord all] retain];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)[_rows count];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    static NSString *cid = @"reccell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (cell == nil) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid] autorelease];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    NSDictionary *r = [_rows objectAtIndex:indexPath.row];
    NSString *result = [r objectForKey:@"result"];
    NSString *msg = [r objectForKey:@"message"];
    cell.textLabel.text = [NSString stringWithFormat:@"%@ · %@", result ? result : @"?", msg ? msg : @""];
    cell.textLabel.font = [UIFont boldSystemFontOfSize:14.0];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@  %@  %@",
                                 [r objectForKey:@"time"] ? [r objectForKey:@"time"] : @"-",
                                 [r objectForKey:@"bytesText"] ? [r objectForKey:@"bytesText"] : @"-",
                                 [r objectForKey:@"dst"] ? [[r objectForKey:@"dst"] lastPathComponent] : @"-"];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *r = [_rows objectAtIndex:indexPath.row];
    NSArray *keys = [NSArray arrayWithObjects:@"time", @"result", @"message", @"src", @"dst",
                     @"bytesText", @"sha256", @"code", @"elapsed", nil];
    NSMutableString *s = [NSMutableString string];
    for (NSString *k in keys) {
        id v = [r objectForKey:k];
        if (v) {
            [s appendFormat:@"%@: %@\n", k, v];
        }
    }
    OMTextViewController *vc = [[OMTextViewController alloc] initWithTitle:@"记录详情" text:s];
    [self.navigationController pushViewController:vc animated:YES];
    [vc release];
}

- (void)dealloc
{
    [_rows release];
    [super dealloc];
}

@end

/* ===================== 运行日志 ===================== */

static NSComparisonResult OMCompareNamesDesc(id a, id b, void *ctx)
{
    (void)ctx;
    return [[b objectForKey:@"name"] compare:[a objectForKey:@"name"]];
}

@implementation OMLogsViewController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"运行日志";
    _rows = [[OMLogFiles() sortedArrayUsingFunction:OMCompareNamesDesc context:NULL] retain];
    OMLog(@"ui: 日志列表 %lu 个文件", (unsigned long)[_rows count]);
    self.navigationItem.rightBarButtonItem =
        [[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                       target:self action:@selector(reload)] autorelease];
}

- (void)reload
{
    [_rows release];
    _rows = [[OMLogFiles() sortedArrayUsingFunction:OMCompareNamesDesc context:NULL] retain];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)[_rows count];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    static NSString *cid = @"logcell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (cell == nil) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid] autorelease];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    NSDictionary *r = [_rows objectAtIndex:indexPath.row];
    cell.textLabel.text = [r objectForKey:@"name"];
    cell.textLabel.font = [UIFont systemFontOfSize:13.0];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@",
                                 OMFormatBytes([[r objectForKey:@"bytes"] unsignedLongLongValue]),
                                 [r objectForKey:@"mtime"]];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *p = [[_rows objectAtIndex:indexPath.row] objectForKey:@"path"];
    NSString *text = OMLogTail(p, 65536);
    if (text == nil) {
        text = [NSString stringWithFormat:@"读取失败：%@", p];
    }
    OMTextViewController *vc = [[OMTextViewController alloc] initWithTitle:[p lastPathComponent] text:text];
    [self.navigationController pushViewController:vc animated:YES];
    [vc release];
}

- (void)dealloc
{
    [_rows release];
    [super dealloc];
}

@end

/* ===================== 纯文本查看 ===================== */

@implementation OMTextViewController

- (id)initWithTitle:(NSString *)t text:(NSString *)text
{
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _navTitle = [t copy];
        _text = [text copy];
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = _navTitle;
    self.view.backgroundColor = [UIColor whiteColor];
    _tv = [[UITextView alloc] initWithFrame:self.view.bounds];
    _tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _tv.editable = NO;
    _tv.font = [UIFont fontWithName:@"Courier" size:11.0];
    if (_tv.font == nil) {
        _tv.font = [UIFont systemFontOfSize:11.0];
    }
    _tv.text = _text ? _text : @"";
    [self.view addSubview:_tv];
}

- (void)dealloc
{
    [_tv release];
    [_text release];
    [_navTitle release];
    [super dealloc];
}

@end

/* ===================== 当前状态 ===================== */

@implementation OMStatusViewController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"当前状态";

    NSMutableArray *rows = [NSMutableArray array];

    OMAddRow(rows, @"应用版本", OMVersionString());
    OMAddRow(rows, @"Bundle ID", [[NSBundle mainBundle] bundleIdentifier]);
    OMAddRow(rows, @"iOS 版本", [[NSProcessInfo processInfo] operatingSystemVersionString]);

    struct utsname u;
    memset(&u, 0, sizeof(u));
    if (uname(&u) == 0) {
        OMAddRow(rows, @"设备型号", [NSString stringWithUTF8String:u.machine]);
    } else {
        OMAddRow(rows, @"设备型号", @"uname 失败");
    }

    OMAddRow(rows, @"容器路径", OMAppHome());
    OMAddRow(rows, @"数据目录", [NSString stringWithFormat:@"%@ (%@)", OMDataDir(), OMDirWritable(OMDataDir()) ? @"可写" : @"不可写"]);
    OMAddRow(rows, @"日志目录", [NSString stringWithFormat:@"%@", OMLogDir()]);
    NSString *logPath = OMLogCurrentPath();
    OMAddRow(rows, @"本次日志", logPath ? logPath : @"未创建");

    OMSettings *s = [OMSettings shared];
    OMAddRow(rows, @"导入目标目录", [NSString stringWithFormat:@"%@ (%@)", s.destDir, OMDirWritable(s.destDir) ? @"可写" : @"不可写"]);
    OMAddRow(rows, @"复制后校验", s.verifyAfterCopy ? @"开启" : @"关闭");
    OMAddRow(rows, @"重名处理", [OMSettings conflictTitle:s.nameConflict]);

    OMAddRow(rows, @"数据目录剩余空间", OMFormatBytes(OMFreeBytes(OMDataDir())));

    NSString *db = @"/var/mobile/Media/iTunes_Control/iTunes/MediaLibrary.sqlitedb";
    NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:db error:NULL];
    if (attr) {
        OMAddRow(rows, @"媒体库文件", [NSString stringWithFormat:@"%@，修改时间 %@",
                            OMFormatBytes([[attr objectForKey:NSFileSize] unsignedLongLongValue]),
                            [attr objectForKey:NSFileModificationDate]]);
    } else {
        OMAddRow(rows, @"媒体库文件", @"不可读或不存在（未做任何写操作）");
    }

    OMAddRow(rows, @"导入记录条数", [NSString stringWithFormat:@"%lu", (unsigned long)[[OMRecord all] count]]);
    NSArray *recs = [OMRecord all];
    if ([recs count] > 0) {
        NSDictionary *r = [recs objectAtIndex:0];
        OMAddRow(rows, @"上次导入", [NSString stringWithFormat:@"%@ · %@ · %@",
                                    [r objectForKey:@"result"], [r objectForKey:@"message"], [r objectForKey:@"time"]]);
    } else {
        OMAddRow(rows, @"上次导入", @"无记录");
    }

    OMAddRow(rows, @"媒体库登记", @"未启用（阶段 2 研究项，当前不写媒体库）");

    NSArray *probes = [OMProbe run];
    for (NSDictionary *p in probes) {
        [rows addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                         [NSString stringWithFormat:@"探针 %@", [p objectForKey:@"path"]], @"k",
                         [NSString stringWithFormat:@"%@/%@ · %@ · %@",
                          [p objectForKey:@"r"], [p objectForKey:@"w"],
                          [p objectForKey:@"open"], [p objectForKey:@"write"]], @"v", nil]];
    }

    _rows = [rows retain];
    OMLog(@"ui: 状态页加载 %lu 项", (unsigned long)[_rows count]);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)[_rows count];
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    return @"运行与任务状态";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    static NSString *cid = @"statuscell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (cell == nil) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid] autorelease];
    }
    NSDictionary *r = [_rows objectAtIndex:indexPath.row];
    cell.textLabel.text = [r objectForKey:@"k"];
    cell.detailTextLabel.text = [r objectForKey:@"v"];
    cell.detailTextLabel.numberOfLines = 2;
    return cell;
}

- (void)dealloc
{
    [_rows release];
    [super dealloc];
}

@end

/* ===================== 设置 ===================== */

@implementation OMSettingsViewController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"设置";
    OMLog(@"ui: 设置页加载");
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    if (section == 0) {
        return 1;
    }
    if (section == 1) {
        return 2;
    }
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    if (section == 0) {
        return @"导入目标";
    }
    if (section == 1) {
        return @"复制策略";
    }
    return @"关于";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section == 1) {
        return @"复制后校验会对写入的文件重新计算 SHA-256 并与源文件比对。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    static NSString *cid = @"setcell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (cell == nil) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:cid] autorelease];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.detailTextLabel.text = @"";

    OMSettings *s = [OMSettings shared];

    if (indexPath.section == 0) {
        cell.textLabel.text = @"目标目录";
        cell.detailTextLabel.text = s.destDir;
        cell.detailTextLabel.font = [UIFont systemFontOfSize:11.0];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleBlue;
    } else if (indexPath.section == 1 && indexPath.row == 0) {
        cell.textLabel.text = @"复制后校验";
        if (_verifySwitch == nil) {
            _verifySwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
            _verifySwitch.on = s.verifyAfterCopy;
            [_verifySwitch addTarget:self action:@selector(verifyToggled:) forControlEvents:UIControlEventValueChanged];
        }
        cell.accessoryView = _verifySwitch;
    } else if (indexPath.section == 1) {
        cell.textLabel.text = @"重名处理";
        cell.detailTextLabel.text = [OMSettings conflictTitle:s.nameConflict];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleBlue;
    } else {
        cell.textLabel.text = @"版本";
        cell.detailTextLabel.text = OMVersionString();
    }
    return cell;
}

- (void)verifyToggled:(id)sender
{
    [OMSettings shared].verifyAfterCopy = _verifySwitch.on;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        OMBrowserViewController *b = [[OMBrowserViewController alloc] initWithPath:[OMSettings shared].destDir
                                                                    directoryMode:YES delegate:self];
        [self.navigationController pushViewController:b animated:YES];
        [b release];
    } else if (indexPath.section == 1 && indexPath.row == 1) {
        NSArray *opts = [NSArray arrayWithObjects:@"自动改名", @"跳过重名", @"覆盖重名", nil];
        OMChoiceViewController *c = [[OMChoiceViewController alloc] initWithTitle:@"重名处理"
                                                                         options:opts
                                                                        selected:[OMSettings shared].nameConflict
                                                                          target:self
                                                                          action:@selector(conflictPicked:)];
        [self.navigationController pushViewController:c animated:YES];
        [c release];
    }
}

- (void)conflictPicked:(NSNumber *)idx
{
    [OMSettings shared].nameConflict = [idx integerValue];
    [self.tableView reloadData];
}

- (void)browser:(OMBrowserViewController *)b didPickPath:(NSString *)path isDirectory:(BOOL)isDir
{
    if (!isDir) {
        return;
    }
    if (!OMPathInsideContainer(path)) {
        OMLog(@"settings: 拒绝容器外目标目录 %@", path);
        UIAlertView *a = [[UIAlertView alloc] initWithTitle:@"只能选容器内目录"
                                                    message:[NSString stringWithFormat:
                                                             @"%@\n不在本 App 容器内。本轮导入只允许写入容器，越界目录一律拒绝。", path]
                                                   delegate:nil cancelButtonTitle:@"知道了" otherButtonTitles:nil];
        [a show];
        [a release];
        [self.tableView reloadData];
        return;
    }
    NSString *detail = nil;
    if (OMWriteProbe(path, &detail)) {
        [OMSettings shared].destDir = path;
    } else {
        OMLog(@"settings: 目标目录不可写 %@ (%@)", path, detail);
        UIAlertView *a = [[UIAlertView alloc] initWithTitle:@"该目录不可写"
                                                    message:[NSString stringWithFormat:@"%@\n%@", path, detail]
                                                   delegate:nil cancelButtonTitle:@"知道了" otherButtonTitles:nil];
        [a show];
        [a release];
    }
    [self.tableView reloadData];
}

- (void)dealloc
{
    [_verifySwitch release];
    [super dealloc];
}

@end

/* ===================== 单选列表 ===================== */

@implementation OMChoiceViewController

- (id)initWithTitle:(NSString *)t options:(NSArray *)opts selected:(NSInteger)sel target:(id)target action:(SEL)action
{
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) {
        _navTitle = [t copy];
        _options = [opts retain];
        _selected = sel;
        _target = target;
        _action = action;
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = _navTitle;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)[_options count];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    static NSString *cid = @"choicecell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (cell == nil) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid] autorelease];
    }
    cell.textLabel.text = [_options objectAtIndex:indexPath.row];
    cell.accessoryType = (indexPath.row == _selected) ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    _selected = indexPath.row;
    [tableView reloadData];
    if (_target && _action) {
        NSNumber *n = [NSNumber numberWithInteger:_selected];
        [_target performSelector:_action withObject:n];
    }
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)dealloc
{
    [_options release];
    [_navTitle release];
    [super dealloc];
}

@end
