// SwitchMTP Batch — a macOS MTP client for Nintendo Switch running DBI.
// Copyright (C) 2025 fratei
//
// This program is free software; you can redistribute it and/or modify it
// under the terms of the GNU General Public License version 2 as published by
// the Free Software Foundation.

// Single source of truth for window sizes.
//
// These numbers used to live in three files (InitialWindowSize,
// BatchWorkspaceWindow and BatchInstallView) and drifted apart: the main
// window silently went back to upstream's 900 x 450 while the workspace kept
// asking for 880 x 520, so the "popup" covered the whole window.
//
// Everything here is expressed in *window frames* — what CGWindowList and the
// Accessibility API report, and what the user perceives as window size. A
// SwiftUI window is `fullSizeContentView`, so its content view runs under the
// title bar; the layout content area is shorter than the frame by the
// title/toolbar strip. Enforcing frames avoids mixing the two coordinate
// spaces, which is what previously made a "1000 x 620 content" window come
// out at 1000 x 672 and kept the floor from being obvious.
//
// Invariant:
//
//   main frame >= 1100 x 680
//   workspace frame <= main frame - (120 x 100)
//
// On the default sizes the workspace is 980 x 580 inside a 1100 x 680 parent:
// 60pt visible left/right and 50pt above/below inside the 1100 x 652 content
// area. See AGENTS.md §5 before changing anything here.

import AppKit

enum WindowMetrics {
    /// The main window's minimum window frame, enforced on every launch and
    /// again whenever the workspace is opened. 1100 wide so the 980 workspace
    /// still leaves 60 pt of the parent visible on either side.
    static let mainMinFrame = NSSize(width: 1100, height: 680)

    /// Upstream's untouched window frame (title bar included). Used only to
    /// recognise a fresh install that has never been sized.
    static let upstreamFrame = NSSize(width: 900, height: 450)

    /// Default workspace window frame. Deliberately 980 x 580 against the
    /// 1100 x 680 parent, which leaves 60pt left/right and 50pt top/bottom.
    /// The wider list column gives the group rows room for title + Title ID +
    /// count + size + advisory badge without truncating the name early; the
    /// extra height shows more member rows once a group is expanded.
    static let workspaceFrame = NSSize(width: 980, height: 580)

    /// The workspace must stay readable, so it may shrink only this far. 890 is
    /// the width at which the filter row (全部 / 有问题 / 仅更新DLC / 仅本体 /
    /// 排序 / 全选 / 全不选 / 仅可选 / 导出) stops clipping its trailing buttons;
    /// 498 is 470 of content plus the 28 pt the transparent title strip takes.
    static let workspaceMinFrame = NSSize(width: 890, height: 498)

    /// The same floor in content coordinates, for SwiftUI's root `minHeight`.
    static let workspaceMinContentHeight: CGFloat = 470

    /// Space that must stay visible around the workspace.
    static let workspaceInset = NSSize(width: 120, height: 100)

    // MARK: - Split columns

    /// The plan-list column may be dragged no narrower than this. It keeps the
    /// row chevron, group checkbox, 28 pt cover, Title ID, count, size and the
    /// trailing `selected/total` visible, with a short title sliver left over;
    /// below it the fixed row chrome starts clipping the expand/collapse arrow.
    static let splitListMinWidth: CGFloat = 420

    /// The list column's preferred width on first open. The list is where the
    /// actual selection work happens, so it gets whatever the detail pane does
    /// not take; 640 keeps title, Title ID, count, size and badge on one line
    /// in the 980pt default workspace, and stays ahead of the pre-1.7.35
    /// default (~589pt).
    static let splitListIdealWidth: CGFloat = 640

    /// Detail pane width range. 300 still fits the cover + summary overview;
    /// 420 keeps the deep-check NCA list from wrapping too aggressively.
    static let splitDetailMinWidth: CGFloat = 300
    static let splitDetailIdealWidth: CGFloat = 330
    static let splitDetailMaxWidth: CGFloat = 420

    /// Starting size for a freshly opened workspace: pulled down to the parent
    /// frame (minus the inset) so the first open never covers the parent, but
    /// never below the readability floor. Only the first frame is derived
    /// here — afterwards the window resizes freely.
    static func workspaceFrameSize(forParentFrame parent: NSSize) -> NSSize {
        let width = max(workspaceMinFrame.width,
                        min(workspaceFrame.width, parent.width - workspaceInset.width))
        let height = max(workspaceMinFrame.height,
                         min(workspaceFrame.height, parent.height - workspaceInset.height))
        return NSSize(width: width, height: height)
    }

    /// Make sure the main window's frame is at least `mainMinFrame`, growing it
    /// back if it was restored (or resized) smaller. Keeps the top-left corner
    /// and keeps the window on screen. Safe to call repeatedly.
    static func enforceMainFloor(on window: NSWindow) {
        // The drag limit has to be expressed in layout content coordinates,
        // not frame coordinates: the window's title/toolbar strip is not
        // resizable, so subtract it once.
        let chromeHeight = max(0, window.frame.height - window.contentLayoutRect.height)
        window.contentMinSize = NSSize(width: mainMinFrame.width,
                                       height: max(1, mainMinFrame.height - chromeHeight))

        var frame = window.frame
        guard frame.width < mainMinFrame.width || frame.height < mainMinFrame.height else {
            return
        }

        let height = max(frame.height, mainMinFrame.height)
        frame.origin.y += frame.height - height
        frame.size = NSSize(width: max(frame.width, mainMinFrame.width), height: height)

        if let visible = window.screen?.visibleFrame {
            if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
            if frame.minY < visible.minY { frame.origin.y = visible.minY }
            if frame.maxX > visible.maxX { frame.origin.x = visible.maxX - frame.width }
            if frame.minX < visible.minX { frame.origin.x = visible.minX }
        }
        window.setFrame(frame, display: true)
    }
}
