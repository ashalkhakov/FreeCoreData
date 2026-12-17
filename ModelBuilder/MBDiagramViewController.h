/* ModelBuilder — the centre's graph (MBDiagram.xib): the model version as
   a UML class diagram (MBDiagram) on DiagramKit's canvas, the window's
   Editor Style "Graph", as Xcode's model editor had it.  Zoomed, printed,
   exported (PDF, PNG, SVG) and arranged again; its boxes moved, as one
   undo step each, to where the model's <elements> keep them.  What is
   picked on it -- an entity, an attribute (its row; the box is dragged by
   it), a relationship (its line or its role's name) -- is the model
   editor's selection, and the selection made elsewhere is picked on it.
   A double-click on an entity's name renames it in place, and one on
   nothing adds an entity there; each item has a menu (MBDiagram.xib's),
   whose items the window's actions carry out on the selection.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license. */
#pragma once
#import <AppKit/AppKit.h>
#import <DiagramKitUI/DiagramKitUI.h>

@class MBModelEditor, MBDiagram, MBSelection;

@interface MBDiagramViewController : NSViewController <DKCanvasDataSource, DKCanvasDelegate>

- (instancetype)init;

@property (nonatomic, strong) MBModelEditor *modelEditor;
/* The diagram drawn: made again from the model whenever it changes. */
@property (nonatomic, strong, readonly) MBDiagram *diagram;

@property (nonatomic, strong) IBOutlet DKCanvasView *canvas;
@property (nonatomic, strong) IBOutlet NSTextField *statusLabel;
/* The items' menus: an entity's, an attribute's, a relationship's, and
   the one for nothing. */
@property (nonatomic, strong) IBOutlet NSMenu *entityMenu;
@property (nonatomic, strong) IBOutlet NSMenu *attributeMenu;
@property (nonatomic, strong) IBOutlet NSMenu *relationshipMenu;
@property (nonatomic, strong) IBOutlet NSMenu *canvasMenu;

/* What the diagram shows, as the model is now. */
- (void)reload;

/* What the status line says of an item: an entity's counts and parent, an
   attribute's row, a relationship's destination and inverse. */
- (NSString *)descriptionOfItem:(MBSelection *)item;

/* A new entity, its box at @a point (diagram points), one undo step. */
- (NSString *)addEntityAtPoint:(NSPoint)point;

/* Every box laid out again, one undo step. */
- (IBAction)arrange:(id)sender;
/* The selected entity's name edited in place. */
- (IBAction)renameEntity:(id)sender;
/* An entity added where the menu for nothing was opened. */
- (IBAction)addEntityHere:(id)sender;
- (IBAction)exportPDF:(id)sender;
- (IBAction)exportPNG:(id)sender;
- (IBAction)exportSVG:(id)sender;

@end
