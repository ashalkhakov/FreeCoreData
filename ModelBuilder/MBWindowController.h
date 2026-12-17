/* ModelBuilder document window — Xcode's three panes, each a part with a
   XIB of its own, assembled in MBDocumentWindow.xib's split views: the
   source list (MBSourceListViewController), the centre -- its tables
   (MBDetailViewController) or its graph (MBDiagramViewController), as
   the Editor Style says -- over the button bar's "+/− Entity", Editor
   Style and "+/− Attribute", and the inspector (MBInspectorViewController).  They
   work through the document's model editor, its selection and its change
   notices; this controller only puts them in place, and has what is the
   window's: the Model menu's versions, validation, compilation and class
   generation, the title, the undo manager, the split views' rule.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license. */
#pragma once
#import <AppKit/AppKit.h>

@class MBModelEditor, MBSourceListViewController, MBDetailViewController, MBInspectorViewController;
@class MBDiagramViewController;

/* What the centre shows, as Xcode's Editor Style: the selected entity's
   tables, or every entity in a UML class diagram. */
typedef NS_ENUM(NSInteger, MBEditorStyle) {
  MBEditorStyleTable = 0,
  MBEditorStyleGraph = 1
};

/* The user default the last style chosen is kept in. */
extern NSString *const MBEditorStyleDefaultsKey;

@interface MBWindowController : NSWindowController <NSSplitViewDelegate, NSWindowDelegate>

/* The panes the parts' views go in. */
@property (nonatomic, strong) IBOutlet NSView *sourceListHost;
@property (nonatomic, strong) IBOutlet NSView *detailHost;
@property (nonatomic, strong) IBOutlet NSView *inspectorHost;

/* Bottom bar */
@property (nonatomic, strong) IBOutlet NSSegmentedControl *entitySegmentedControl;
@property (nonatomic, strong) IBOutlet NSSegmentedControl *propertySegmentedControl;
@property (nonatomic, strong) IBOutlet NSSegmentedControl *editorStyleControl;

@property (nonatomic, strong, readonly) MBSourceListViewController *sourceListController;
@property (nonatomic, strong, readonly) MBDetailViewController *detailController;
@property (nonatomic, strong, readonly) MBInspectorViewController *inspectorController;
@property (nonatomic, strong, readonly) MBDiagramViewController *diagramController;

/* The centre's style; set, it is shown, and kept for the next window. */
@property (nonatomic) MBEditorStyle editorStyle;

/* The edited version's editor (the document's). */
@property (nonatomic, readonly) MBModelEditor *modelEditor;

/* The bar's +/−: an entity, fetch request or configuration; an attribute
   or relationship. */
- (IBAction)sourceSegmentClicked:(id)sender;
- (IBAction)propertySegmentClicked:(id)sender;
/* The bar's Editor Style, and the Model menu's (by tag). */
- (IBAction)editorStyleChanged:(id)sender;
- (IBAction)showEditorStyle:(id)sender;
/* Delete, from the graph: the selected entity, attribute or relationship. */
- (IBAction)delete:(id)sender;

@end
