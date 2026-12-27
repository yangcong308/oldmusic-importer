#import <UIKit/UIKit.h>
#import "OMCore.h"

/* ---------- 应用代理 ---------- */
@interface OMAppDelegate : UIResponder <UIApplicationDelegate> {
    UIWindow *_window;
}
@end

/* ---------- 主菜单 ---------- */
@interface OMRootViewController : UITableViewController
@end

/* ---------- 路径选择回调 ---------- */
@class OMBrowserViewController;
@protocol OMPathPickerDelegate
- (void)browser:(OMBrowserViewController *)b didPickPath:(NSString *)path isDirectory:(BOOL)isDir;
@end

/* ---------- 文件浏览 ---------- */
@interface OMBrowserViewController : UITableViewController {
    NSString *_dir;
    NSArray *_dirs;
    NSArray *_files;
    BOOL _dirMode;
    id _delegate;
    NSString *_loadError;
}
- (id)initWithPath:(NSString *)path directoryMode:(BOOL)dirMode delegate:(id)del;
@end

/* ---------- 导入 ---------- */
@class OMCopyEngine;
@interface OMImportViewController : UIViewController <OMPathPickerDelegate, UIAlertViewDelegate> {
    NSString *_source;
    UILabel *_srcLabel;
    UILabel *_dstLabel;
    UILabel *_statusLabel;
    UIProgressView *_bar;
    UIButton *_pickButton;
    UIButton *_actionButton;
    OMCopyEngine *_engine;
    BOOL _running;
}
- (id)initWithSourcePath:(NSString *)src;
- (void)beginCopy;
@end

/* ---------- 记录 / 日志 / 文本 / 状态 / 设置 ---------- */
@interface OMRecordsViewController : UITableViewController {
    NSArray *_rows;
}
@end

@interface OMLogsViewController : UITableViewController {
    NSArray *_rows;
}
@end

@interface OMTextViewController : UIViewController {
    UITextView *_tv;
    NSString *_text;
    NSString *_navTitle;
}
- (id)initWithTitle:(NSString *)t text:(NSString *)text;
@end

@interface OMStatusViewController : UITableViewController {
    NSArray *_rows;
}
@end

@interface OMSettingsViewController : UITableViewController <OMPathPickerDelegate> {
    UISwitch *_verifySwitch;
}
@end

@interface OMChoiceViewController : UITableViewController {
    NSArray *_options;
    NSInteger _selected;
    id _target;
    SEL _action;
    NSString *_navTitle;
}
- (id)initWithTitle:(NSString *)t options:(NSArray *)opts selected:(NSInteger)sel target:(id)target action:(SEL)action;
@end
