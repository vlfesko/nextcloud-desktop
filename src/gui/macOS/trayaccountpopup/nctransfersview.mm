/*
 * SPDX-FileCopyrightText: 2026 Volodymyr Fesko
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#import "nctransfersview.h"

#import "ncactionrow.h"
#import "ncsectionheaderrow.h"
#import "trayaccountpopupimageutils.h"
#import "trayaccountpopupviewutils.h"

#include "common/utility.h"
#include "macOS/fileprovider.h"
#include "macOS/fileproviderservice.h"
#include "macOS/fileproviderutils.h"
#include "macOS/fileproviderxpc.h"

#include <QCoreApplication>
#include <QDateTime>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLocale>
#include <QStringList>

#include <climits>

#import <FileProvider/FileProvider.h>

static_assert(__has_feature(objc_arc), "nctransfersview requires ARC.");

using namespace OCC::Mac::TrayPopupImageUtils;
using namespace OCC::Mac::TrayPopupViewUtils;

namespace {

/// On a low screen fewer files are listed, so the popup with its activity below still fits.
int listedTransfers()
{
    const auto screen = NSScreen.mainScreen;
    return screen && screen.visibleFrame.size.height < 900.0 ? 3 : 5;
}
constexpr CGFloat kTransferRowHeight = 38.0;
constexpr CGFloat kStatusRowHeight = 40.0;
const QString kDot = QStringLiteral(" ") + QChar(0x00B7) + QStringLiteral(" ");

QString tr(const char *text)
{
    return QCoreApplication::translate("MacCloudStatus", text);
}

QString trCount(const char *text, const int count)
{
    return QCoreApplication::translate("MacCloudStatus", text, nullptr, count);
}

QString speedText(const qint64 bytesPerSecond)
{
    return tr("%1/s").arg(OCC::Utility::octetsToString(bytesPerSecond));
}

NSTextField *makeLabel(const CGFloat size, NSColor *color)
{
    auto label = [NSTextField labelWithString:@""];
    label.font = [NSFont systemFontOfSize:size];
    label.textColor = color;
    label.lineBreakMode = NSLineBreakByTruncatingMiddle;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    return label;
}

/// What the system still has to send and to fetch for a domain: the files and the bytes left.
/// The system fills these progresses in a while after they are asked for, so they are kept.
struct Pending
{
    qint64 files = 0;
    qint64 bytes = 0;
};

Pending pendingFor(NSString *domainIdentifier)
{
    static NSMutableDictionary<NSString *, NSArray<NSProgress *> *> *kept = [NSMutableDictionary dictionary];

    auto progresses = kept[domainIdentifier];
    if (!progresses) {
        const auto manager = OCC::Mac::FileProviderUtils::managerForDomainIdentifier(QString::fromNSString(domainIdentifier));
        if (!manager) {
            return {};
        }
        progresses = @[
            [manager globalProgressForKind:NSProgressFileOperationKindUploading],
            [manager globalProgressForKind:NSProgressFileOperationKindDownloading],
        ];
        kept[domainIdentifier] = progresses;
    }

    Pending pending;
    for (NSProgress *progress in progresses) {
        const auto files = progress.fileTotalCount.longLongValue - progress.fileCompletedCount.longLongValue;
        const auto bytes = progress.totalUnitCount - progress.completedUnitCount;
        pending.files += qMax<qint64>(files, 0);
        // Without a file count the units are not bytes of files waiting.
        pending.bytes += files > 0 ? qMax<qint64>(bytes, 0) : 0;
    }
    return pending;
}

} // namespace

#pragma mark - One transfer

@interface NCTransferRow : NSView
- (instancetype)initWithWidth:(CGFloat)width;
- (void)showName:(NSString *)name detail:(NSString *)detail upload:(BOOL)upload fraction:(double)fraction;
@end

@implementation NCTransferRow {
    NSImageView *_icon;
    NSTextField *_name;
    NSTextField *_detail;
    NSProgressIndicator *_bar;
    BOOL _upload;
    BOOL _hasIcon;
}

- (instancetype)initWithWidth:(CGFloat)width
{
    self = [super init];
    if (!self) return nil;

    self.translatesAutoresizingMaskIntoConstraints = NO;

    _icon = [[NSImageView alloc] init];
    _icon.contentTintColor = NSColor.secondaryLabelColor;
    _icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    _icon.translatesAutoresizingMaskIntoConstraints = NO;

    _name = makeLabel(13.0, NSColor.labelColor);
    _detail = makeLabel(11.0, NSColor.secondaryLabelColor);
    _detail.alignment = NSTextAlignmentRight;
    [_detail setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [_detail setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];

    _bar = [[NSProgressIndicator alloc] init];
    _bar.style = NSProgressIndicatorStyleBar;
    _bar.controlSize = NSControlSizeMini;
    _bar.indeterminate = NO;
    _bar.minValue = 0.0;
    _bar.maxValue = 1.0;
    _bar.translatesAutoresizingMaskIntoConstraints = NO;

    for (NSView *view in @[_icon, _name, _detail, _bar]) {
        [self addSubview:view];
    }

    [NSLayoutConstraint activateConstraints:@[
        [self.heightAnchor constraintEqualToConstant:kTransferRowHeight],
        [self.widthAnchor constraintEqualToConstant:width],
        [_icon.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:kHPad],
        [_icon.topAnchor constraintEqualToAnchor:self.topAnchor constant:5.0],
        [_icon.widthAnchor constraintEqualToConstant:kActivityPreviewIconSize],
        [_icon.heightAnchor constraintEqualToConstant:kActivityPreviewIconSize],
        [_name.leadingAnchor constraintEqualToAnchor:_icon.trailingAnchor constant:8.0],
        [_name.centerYAnchor constraintEqualToAnchor:_icon.centerYAnchor],
        [_detail.leadingAnchor constraintGreaterThanOrEqualToAnchor:_name.trailingAnchor constant:8.0],
        [_detail.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-kHPad],
        [_detail.firstBaselineAnchor constraintEqualToAnchor:_name.firstBaselineAnchor],
        [_bar.leadingAnchor constraintEqualToAnchor:_name.leadingAnchor],
        [_bar.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-kHPad],
        [_bar.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-5.0],
    ]];

    return self;
}

- (void)showName:(NSString *)name detail:(NSString *)detail upload:(BOOL)upload fraction:(double)fraction
{
    if (!_hasIcon || _upload != upload) {
        _icon.image = systemSymbolImage(upload ? QStringLiteral("arrow.up.circle") : QStringLiteral("arrow.down.circle"), 14.0);
        _upload = upload;
        _hasIcon = YES;
    }
    if (![_name.stringValue isEqualToString:name]) {
        _name.stringValue = name;
        self.toolTip = name;
    }
    _detail.stringValue = detail;
    // Negative: the item has no bytes to count (a folder, a rename), so there is nothing to draw.
    _bar.hidden = fraction < 0.0;
    _bar.doubleValue = qBound(0.0, fraction, 1.0);
}

@end

#pragma mark - The block

@implementation NCTransfersView {
    NSString *_domainIdentifier;
    CGFloat _width;
    NCActionHoverBlock _hoverAction;
    dispatch_block_t _onResize;
    NSStackView *_stack;
    NSTextField *_status;
    NSTextField *_statusDetail;
    NSMutableArray<NCTransferRow *> *_rows;
    NSView *_moreRow;
    NSTextField *_more;
    NSView *_failedRow;
    NSTextField *_failed;
    NCActionRow *_revealRow;
    NSArray<NSDictionary<NSString *, NSString *> *> *_failedPlaces; //!< name, item, parent of what is not synchronized.
    NSStackView *_pauseStack;
    NSString *_pauseShown; //!< Which pause rows are there now, so they are built again only when that changes.
    BOOL _pauseChoice;     //!< The four lengths of a pause are shown.
    CGFloat _lastHeight;
    int _listed;
    QMetaObject::Connection _connection;
    NSTimer *_timer; //!< The system's count of what is left changes without a report of the extension.
}

- (NSView *)textRowWithLabels:(NSArray<NSTextField *> *)labels height:(CGFloat)height
{
    auto row = [[NSView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    auto column = [NSStackView stackViewWithViews:labels];
    column.orientation = NSUserInterfaceLayoutOrientationVertical;
    column.alignment = NSLayoutAttributeLeading;
    column.spacing = 2.0;
    column.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:column];
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:height],
        [row.widthAnchor constraintEqualToConstant:_width],
        [column.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:kHPad],
        [column.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor constant:-kHPad],
        [column.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
    ]];
    for (NSTextField *label in labels) {
        [label.widthAnchor constraintLessThanOrEqualToConstant:_width - kHPad * 2.0].active = YES;
    }
    return row;
}

- (instancetype)initWithWidth:(CGFloat)width
             domainIdentifier:(NSString *)domainIdentifier
                  hoverAction:(NCActionHoverBlock)hoverAction
                     onResize:(dispatch_block_t)onResize
{
    self = [super init];
    if (!self) return nil;

    _domainIdentifier = [domainIdentifier copy];
    _width = width;
    _hoverAction = [hoverAction copy];
    _onResize = [onResize copy];
    _lastHeight = -1.0;
    _listed = listedTransfers();
    self.translatesAutoresizingMaskIntoConstraints = NO;

    _stack = [[NSStackView alloc] init];
    _stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    _stack.alignment = NSLayoutAttributeLeading;
    _stack.spacing = 0.0;
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_stack];
    [NSLayoutConstraint activateConstraints:@[
        [self.widthAnchor constraintEqualToConstant:width],
        [_stack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [_stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
    ]];

    [_stack addArrangedSubview:[[NCSectionHeaderRow alloc] initWithTitle:tr("Synchronization").toNSString() width:width]];

    _status = makeLabel(13.0, NSColor.labelColor);
    _status.lineBreakMode = NSLineBreakByTruncatingTail;
    _statusDetail = makeLabel(11.0, NSColor.secondaryLabelColor);
    _statusDetail.lineBreakMode = NSLineBreakByTruncatingTail;
    [_stack addArrangedSubview:[self textRowWithLabels:@[_status, _statusDetail] height:kStatusRowHeight]];

    _rows = [NSMutableArray array];
    for (auto index = 0; index < _listed; ++index) {
        auto row = [[NCTransferRow alloc] initWithWidth:width];
        row.hidden = YES;
        [_rows addObject:row];
        [_stack addArrangedSubview:row];
    }

    _more = makeLabel(11.0, NSColor.secondaryLabelColor);
    _moreRow = [self textRowWithLabels:@[_more] height:20.0];
    _moreRow.hidden = YES;
    [_stack addArrangedSubview:_moreRow];

    _failed = makeLabel(11.0, NSColor.systemRedColor);
    _failed.lineBreakMode = NSLineBreakByTruncatingTail;
    _failedRow = [self textRowWithLabels:@[_failed] height:20.0];
    _failedRow.hidden = YES;
    [_stack addArrangedSubview:_failedRow];

    __weak NCTransfersView *revealing = self;
    _revealRow = [self pauseRowWithTitle:tr("Show not synchronized in Finder") symbol:QStringLiteral("folder") action:^{
        [revealing revealFailed];
    }];
    _revealRow.hidden = YES;
    [_stack addArrangedSubview:_revealRow];

    _pauseStack = [[NSStackView alloc] init];
    _pauseStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    _pauseStack.alignment = NSLayoutAttributeLeading;
    _pauseStack.spacing = 0.0;
    _pauseStack.translatesAutoresizingMaskIntoConstraints = NO;
    [_stack addArrangedSubview:_pauseStack];

    __weak NCTransfersView *weakSelf = self;
    const auto service = OCC::Mac::FileProvider::instance() ? OCC::Mac::FileProvider::instance()->service() : nullptr;
    if (service) {
        const auto shownDomain = QString::fromNSString(_domainIdentifier);
        _connection = QObject::connect(service, &OCC::Mac::FileProviderService::transfersChanged, service,
            [weakSelf, shownDomain](const QString &changedDomain) {
                if (changedDomain == shownDomain) {
                    [weakSelf refresh];
                }
            });
    }

    _timer = [NSTimer timerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *) {
        NCTransfersView *view = weakSelf;
        if (view.window.isVisible) {
            [view refresh];
        }
    }];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];

    [self refresh];
    return self;
}

- (void)dealloc
{
    [_timer invalidate];
    if (_connection) {
        QObject::disconnect(_connection);
    }
}

/// Opens the folders of the items which are not synchronized and selects them, so they can be renamed or moved.
- (void)revealFailed
{
    NSArray<NSDictionary<NSString *, NSString *> *> *places = [_failedPlaces copy];
    const auto manager = OCC::Mac::FileProviderUtils::managerForDomainIdentifier(QString::fromNSString(_domainIdentifier));
    if (places.count == 0 || manager == nil) {
        return;
    }

    auto urls = [NSMutableArray<NSURL *> array];
    auto group = dispatch_group_create();

    for (NSDictionary<NSString *, NSString *> *place in places) {
        // An item which the server never took has no identifier of its own to ask with: it is found in its folder.
        const auto inFolder = place[@"parent"].length > 0;
        auto identifier = inFolder ? place[@"parent"] : place[@"item"];
        if (identifier.length == 0) {
            continue;
        }

        dispatch_group_enter(group);
        [manager getUserVisibleURLForItemIdentifier:identifier completionHandler:^(NSURL *url, NSError *) {
            if (url != nil) {
                auto found = inFolder ? [url URLByAppendingPathComponent:place[@"name"]] : url;
                // Renamed or moved since: its folder is still the place to look.
                if (inFolder && ![NSFileManager.defaultManager fileExistsAtPath:found.path]) {
                    found = url;
                }
                @synchronized(urls) {
                    if (![urls containsObject:found]) {
                        [urls addObject:found];
                    }
                }
            }
            dispatch_group_leave(group);
        }];
    }

    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        // Finder opens a window for each folder: the first few folders are shown, the rest once these are dealt with.
        static const NSUInteger shownFolders = 5;
        auto folders = [NSMutableOrderedSet<NSString *> orderedSet];
        auto shown = [NSMutableArray<NSURL *> array];

        for (NSURL *url in urls) {
            auto folder = url.URLByDeletingLastPathComponent.path;
            if (![folders containsObject:folder]) {
                if (folders.count == shownFolders) {
                    continue;
                }
                [folders addObject:folder];
            }
            [shown addObject:url];
        }

        if (shown.count > 0) {
            [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:shown];
        }
    });
}

- (void)pauseUntil:(double)timestamp
{
    _pauseChoice = NO;
    if (const auto fileProvider = OCC::Mac::FileProvider::instance(); fileProvider && fileProvider->xpc()) {
        fileProvider->xpc()->setSyncPausedUntil(timestamp);
    }
    // The extension answers with a report of its own; until then the rows go back to one.
    [self refresh];
}

- (NCActionRow *)pauseRowWithTitle:(const QString &)title symbol:(const QString &)symbol action:(dispatch_block_t)action
{
    return [[NCActionRow alloc] initWithTitle:title.toNSString()
                                         icon:symbol.isEmpty() ? nil : systemSymbolImage(symbol, 14.0)
                                        width:_width
                                      enabled:YES
                                       action:action
                                  hoverAction:_hoverAction];
}

- (void)showPauseRowsForPaused:(BOOL)paused
{
    auto wanted = paused ? @"resume" : (_pauseChoice ? @"choice" : @"pause");
    if ([_pauseShown isEqualToString:wanted]) {
        return;
    }
    _pauseShown = wanted;

    for (NSView *view in [_pauseStack.arrangedSubviews copy]) {
        [_pauseStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }

    __weak NCTransfersView *weakSelf = self;

    if (paused) {
        [_pauseStack addArrangedSubview:[self pauseRowWithTitle:tr("Resume synchronization") symbol:QStringLiteral("play.circle") action:^{
            [weakSelf pauseUntil:0.0];
        }]];
        return;
    }

    if (!_pauseChoice) {
        [_pauseStack addArrangedSubview:[self pauseRowWithTitle:tr("Pause synchronization\342\200\246") symbol:QStringLiteral("pause.circle") action:^{
            [weakSelf showPauseChoice];
        }]];
        return;
    }

    [_pauseStack addArrangedSubview:[self pauseRowWithTitle:tr("Pause for 30 minutes") symbol:QStringLiteral("pause.circle") action:^{
        [weakSelf pauseUntil:QDateTime::currentSecsSinceEpoch() + 30 * 60];
    }]];
    [_pauseStack addArrangedSubview:[self pauseRowWithTitle:tr("Pause for 1 hour") symbol:QStringLiteral("pause.circle") action:^{
        [weakSelf pauseUntil:QDateTime::currentSecsSinceEpoch() + 60 * 60];
    }]];
    [_pauseStack addArrangedSubview:[self pauseRowWithTitle:tr("Pause until tomorrow") symbol:QStringLiteral("pause.circle") action:^{
        // Tomorrow begins at eight in the morning: a pause set in the evening lasts the night.
        const auto tomorrow = QDateTime(QDate::currentDate().addDays(1), QTime(8, 0));
        [weakSelf pauseUntil:tomorrow.toSecsSinceEpoch()];
    }]];
    [_pauseStack addArrangedSubview:[self pauseRowWithTitle:tr("Pause until I resume") symbol:QStringLiteral("pause.circle") action:^{
        [weakSelf pauseUntil:-1.0];
    }]];
}

- (void)showPauseChoice
{
    _pauseChoice = YES;
    [self refresh];
}

- (void)refresh
{
    const auto service = OCC::Mac::FileProvider::instance() ? OCC::Mac::FileProvider::instance()->service() : nullptr;
    const auto text = service ? service->transfers(QString::fromNSString(_domainIdentifier)) : QString();
    const auto snapshot = QJsonDocument::fromJson(text.toUtf8()).object();

    const auto transfers = snapshot.value(QStringLiteral("transfers")).toArray();
    const auto count = snapshot.value(QStringLiteral("count")).toInt();
    const auto uploadSpeed = static_cast<qint64>(snapshot.value(QStringLiteral("uploadSpeed")).toDouble());
    const auto downloadSpeed = static_cast<qint64>(snapshot.value(QStringLiteral("downloadSpeed")).toDouble());
    const auto pausedUntil = snapshot.value(QStringLiteral("pausedUntil")).toDouble();
    const auto paused = pausedUntil != 0.0;
    QStringList failed;
    for (const auto &name : snapshot.value(QStringLiteral("failed")).toArray()) {
        failed.append(name.toString());
    }

    auto places = [NSMutableArray<NSDictionary<NSString *, NSString *> *> array];
    for (const auto &value : snapshot.value(QStringLiteral("failedPlaces")).toArray()) {
        const auto place = value.toObject();
        [places addObject:@{
            @"name": place.value(QStringLiteral("name")).toString().toNSString(),
            @"item": place.value(QStringLiteral("item")).toString().toNSString(),
            @"parent": place.value(QStringLiteral("parent")).toString().toNSString(),
        }];
    }
    _failedPlaces = places;
    _revealRow.hidden = places.count == 0;

    const auto pending = pendingFor(_domainIdentifier);
    const auto filesLeft = qMax<qint64>(pending.files, count);

    QString status;
    QStringList detail;

    if (paused) {
        if (pausedUntil < 0.0) {
            status = tr("Synchronization is paused");
        } else {
            const auto until = QDateTime::fromSecsSinceEpoch(static_cast<qint64>(pausedUntil));
            const auto sameDay = until.date() == QDate::currentDate();
            status = tr("Synchronization is paused until %1")
                         .arg(QLocale().toString(until, sameDay ? QLocale().timeFormat(QLocale::ShortFormat) : QLocale().dateTimeFormat(QLocale::ShortFormat)));
        }
        if (filesLeft > 0) {
            detail.append(trCount("%n file(s) waiting", static_cast<int>(qMin<qint64>(filesLeft, INT_MAX))));
        }
    } else if (filesLeft > 0) {
        status = trCount("Synchronizing %n file(s)", static_cast<int>(qMin<qint64>(filesLeft, INT_MAX)));
        if (uploadSpeed > 0) {
            detail.append((QString(QChar(0x2191)) + QLatin1Char(' ')) + speedText(uploadSpeed));
        }
        if (downloadSpeed > 0) {
            detail.append((QString(QChar(0x2193)) + QLatin1Char(' ')) + speedText(downloadSpeed));
        }
        const auto speed = uploadSpeed + downloadSpeed;
        if (pending.bytes > 0 && speed > 0) {
            const auto seconds = static_cast<quint64>(pending.bytes / speed);
            detail.append(tr("about %1 left").arg(OCC::Utility::durationToDescriptiveString1(qMax<quint64>(seconds, 1) * 1000)));
        }
    } else if (!failed.isEmpty()) {
        status = trCount("%n item(s) not synchronized", static_cast<int>(failed.size()));
    } else {
        status = tr("Everything is synchronized");
    }

    _status.stringValue = status.toNSString();
    _statusDetail.stringValue = detail.join(kDot).toNSString();
    _statusDetail.hidden = detail.isEmpty();

    for (auto index = 0; index < _listed; ++index) {
        NCTransferRow *row = _rows[index];
        if (paused || index >= transfers.size()) {
            row.hidden = YES;
            continue;
        }

        const auto transfer = transfers.at(index).toObject();
        const auto bytes = static_cast<qint64>(transfer.value(QStringLiteral("bytes")).toDouble());
        const auto done = static_cast<qint64>(transfer.value(QStringLiteral("done")).toDouble());
        const auto speed = static_cast<qint64>(transfer.value(QStringLiteral("speed")).toDouble());

        QString rowDetail;
        if (bytes > 0) {
            rowDetail = tr("%1 % of %2").arg(done * 100 / bytes).arg(OCC::Utility::octetsToString(bytes));
            if (speed > 0) {
                rowDetail += kDot + speedText(speed);
            }
        }

        [row showName:transfer.value(QStringLiteral("name")).toString().toNSString()
               detail:rowDetail.toNSString()
               upload:transfer.value(QStringLiteral("upload")).toBool()
             fraction:bytes > 0 ? static_cast<double>(done) / static_cast<double>(bytes) : -1.0];
        row.hidden = NO;
    }

    const auto shown = paused ? 0 : qMin<qint64>(transfers.size(), _listed);
    const auto more = paused ? 0 : filesLeft - shown;
    _moreRow.hidden = more <= 0 || shown == 0;
    if (more > 0) {
        _more.stringValue = trCount("and %n more", static_cast<int>(qMin<qint64>(more, INT_MAX))).toNSString();
    }

    // When nothing else is going on the status line says it already.
    const auto failedBeside = !failed.isEmpty() && (paused || filesLeft > 0);
    _failedRow.hidden = !failedBeside;
    if (!failed.isEmpty()) {
        const auto names = failed.join(QStringLiteral(", "));
        _failed.stringValue = tr("Not synchronized: %1").arg(names).toNSString();
        _failedRow.toolTip = failed.join(QStringLiteral("\n")).toNSString();
        _status.toolTip = failedBeside ? nil : _failedRow.toolTip;
    } else {
        _status.toolTip = nil;
    }

    [self showPauseRowsForPaused:paused];

    [self layoutSubtreeIfNeeded];
    const auto height = _stack.fittingSize.height;
    if (height != _lastHeight) {
        const auto first = _lastHeight < 0.0;
        _lastHeight = height;
        if (!first && _onResize) {
            _onResize();
        }
    }
}

@end
