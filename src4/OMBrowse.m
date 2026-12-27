#import "OMApp.h"

#import <unistd.h>
#import <errno.h>

@implementation OMBrowserViewController

- (id)initWithPath:(NSString *)path directoryMode:(BOOL)dirMode delegate:(id)del
{
    self = [super initWithStyle:UITableViewStylePlain];
    if (self) {
        _dir = [(path ? path : @"/") copy];
        _dirMode = dirMode;
        _delegate = del;
        _dirs = [[NSArray alloc] init];
        _files = [[NSArray alloc] init];
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = [_dir lastPathComponent];
    if (self.title == nil || [self.title length] == 0) {
        self.title = @"/";
    }
    if (_dirMode) {
        self.navigationItem.rightBarButtonItem =
            [[[UIBarButtonItem alloc] initWithTitle:@"选择此目录"
                                              style:UIBarButtonItemStylePlain
                                             target:self
                                             action:@selector(pickCurrentDir)] autorelease];
    }
    if ([[_dir stringByDeletingLastPathComponent] length] > 0 &&
        ![_dir isEqualToString:@"/"] && ![_dir isEqualToString:[_dir stringByDeletingLastPathComponent]]) {
        self.navigationItem.leftBarButtonItem =
            [[[UIBarButtonItem alloc] initWithTitle:@"上一级"
                                              style:UIBarButtonItemStylePlain
                                             target:self
                                             action:@selector(goUp)] autorelease];
    }
    [self loadDir];
}

- (void)loadDir
{
    OMLog(@"browse: 打开 %@ (目录模式=%@)", _dir, _dirMode ? @"YES" : @"NO");
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    NSArray *names = [fm contentsOfDirectoryAtPath:_dir error:&err];

    [_dirs release];
    [_files release];
    [_loadError release];
    _dirs = [[NSArray alloc] init];
    _files = [[NSArray alloc] init];
    _loadError = nil;

    if (names == nil) {
        _loadError = [[NSString stringWithFormat:@"无法列出目录：%@\naccess(R)=%@  错误=%@\n%@",
                       _dir,
                       (access([_dir fileSystemRepresentation], R_OK) == 0) ? @"可以" : @"不可以",
                       [err localizedDescription],
                       (access([_dir fileSystemRepresentation], R_OK) == 0) ? @"" : OMErrnoText(errno)] copy];
        OMLog(@"browse: 列目录失败 %@ -> %@", _dir, _loadError);
        [self.tableView reloadData];
        return;
    }

    NSMutableArray *ds = [NSMutableArray array];
    NSMutableArray *fs = [NSMutableArray array];
    for (NSString *n in names) {
        NSString *p = [_dir stringByAppendingPathComponent:n];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:p isDirectory:&isDir]) {
            if (isDir) {
                [ds addObject:n];
            } else {
                [fs addObject:n];
            }
        }
    }
    _dirs = [[ds sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)] retain];
    _files = [[fs sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)] retain];
    OMLog(@"browse: %@ 下 %lu 个目录 / %lu 个文件",
          _dir, (unsigned long)[_dirs count], (unsigned long)[_files count]);
    [self.tableView reloadData];
}

- (void)goUp
{
    NSString *parent = [_dir stringByDeletingLastPathComponent];
    OMBrowserViewController *b = [[OMBrowserViewController alloc] initWithPath:parent
                                                                directoryMode:_dirMode
                                                                     delegate:_delegate];
    [self.navigationController pushViewController:b animated:YES];
    [b release];
}

- (void)pickCurrentDir
{
    if (_delegate && [_delegate respondsToSelector:@selector(browser:didPickPath:isDirectory:)]) {
        [_delegate browser:self didPickPath:_dir isDirectory:YES];
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return _loadError ? 1 : 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    if (_loadError) {
        return @"读取失败";
    }
    return (section == 0) ? @"目录" : @"文件";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    if (_loadError) {
        return 1;
    }
    if (section == 0) {
        return (NSInteger)[_dirs count];
    }
    return (NSInteger)[_files count];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    static NSString *cid = @"browsecell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (cell == nil) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid] autorelease];
    }
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.detailTextLabel.text = @"";

    if (_loadError) {
        cell.textLabel.text = @"无法读取";
        cell.textLabel.font = [UIFont systemFontOfSize:13.0];
        cell.detailTextLabel.text = _loadError;
        cell.detailTextLabel.numberOfLines = 4;
        return cell;
    }

    NSArray *list = (indexPath.section == 0) ? _dirs : _files;
    NSString *name = [list objectAtIndex:indexPath.row];
    NSString *p = [_dir stringByAppendingPathComponent:name];
    cell.textLabel.text = name;
    cell.textLabel.font = [UIFont systemFontOfSize:14.0];

    if (indexPath.section == 0) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:p error:NULL];
        if (attr) {
            cell.detailTextLabel.text = OMFormatBytes([[attr objectForKey:NSFileSize] unsignedLongLongValue]);
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_loadError) {
        return;
    }
    NSArray *list = (indexPath.section == 0) ? _dirs : _files;
    NSString *name = [list objectAtIndex:indexPath.row];
    NSString *p = [_dir stringByAppendingPathComponent:name];

    if (indexPath.section == 0) {
        OMBrowserViewController *b = [[OMBrowserViewController alloc] initWithPath:p
                                                                    directoryMode:_dirMode
                                                                         delegate:_delegate];
        [self.navigationController pushViewController:b animated:YES];
        [b release];
        return;
    }

    if (_dirMode) {
        UIAlertView *a = [[UIAlertView alloc] initWithTitle:@"这是文件"
                                                    message:@"当前处于“选择目录”模式，请点击右上角选择此目录，或进入其它目录。"
                                                   delegate:nil cancelButtonTitle:@"知道了" otherButtonTitles:nil];
        [a show];
        [a release];
        return;
    }

    OMLog(@"browse: 选中文件 %@", p);
    if (_delegate && [_delegate respondsToSelector:@selector(browser:didPickPath:isDirectory:)]) {
        [_delegate browser:self didPickPath:p isDirectory:NO];
    }
}

- (void)dealloc
{
    [_dir release];
    [_dirs release];
    [_files release];
    [_loadError release];
    [super dealloc];
}

@end
