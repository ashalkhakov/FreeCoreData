/* ModelBuilder — the centre's graph (see MBDiagramViewController.h).
   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license. */
#import "MBDiagramViewController.h"
#import "MBDiagram.h"
#import "MBModelEditor.h"
#import "MBEditors.h"
#import "MBWindowSupport.h"
#import "CDModelCompiler.h"
#import <objc/runtime.h>

/* What a canvas item is: the canvas's items are MBSelections. */
static MBSelectionKind MBKindOf(id item)
{
  return [item isKindOfClass:[MBSelection class]] ? ((MBSelection *)item).kind : MBSelectionNone;
}

static NSString *MBCount(NSUInteger count, NSString *one, NSString *many)
{
  return [NSString stringWithFormat:@"%lu %@", (unsigned long)count, count == 1 ? one : many];
}

@implementation MBDiagramViewController {
  MBDiagram *_diagram;
  BOOL _placing;     /* our own move under way: the diagram has it already */
  BOOL _selecting;   /* the canvas's selection being given to the editor */
  NSPoint _menuPoint;
}

- (instancetype)init
{
  return [super initWithNibName:@"MBDiagram" bundle:[NSBundle bundleForClass:[self class]]];
}

- (void)dealloc
{
  [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)setModelEditor:(MBModelEditor *)modelEditor
{
  NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
  if (_modelEditor) {
    [center removeObserver:self name:MBModelEditorDidChangeNotification object:_modelEditor];
    [center removeObserver:self name:MBModelEditorSelectionDidChangeNotification object:_modelEditor];
  }
  _modelEditor = modelEditor;
  if (_modelEditor) {
    [center addObserver:self selector:@selector(modelDidChange:)
                   name:MBModelEditorDidChangeNotification object:_modelEditor];
    [center addObserver:self selector:@selector(selectionDidChange:)
                   name:MBModelEditorSelectionDidChangeNotification object:_modelEditor];
  }
  [self reload];
}

- (MBDiagram *)diagram
{
  return _diagram;
}

/* The diagram made again from the model, its boxes where the model keeps
   them; those it laid out kept there too. */
- (void)reload
{
  (void)self.view;
  MBModelEditor *editor = _modelEditor;
  _diagram = editor ? [[MBDiagram alloc] initWithModel:editor.model measure:[DKAppKitSurface surface]
                                                layouts:editor.entityLayouts following:_diagram] : nil;
  if (_diagram.laidOut.count)
    [editor keepLayouts:[[_diagram layouts] dictionaryWithValuesForKeys:_diagram.laidOut]];
  _canvas.selection = [self itemsShowing:editor.selection];
  [_canvas reloadData];
  [self showStatus];
}

- (void)modelDidChange:(NSNotification *)notification
{
  (void)notification;
  if (_placing) {
    [_canvas reloadData];
    [self showStatus];
    return;
  }
  [self reload];
}

- (void)selectionDidChange:(NSNotification *)notification
{
  (void)notification;
  if (_selecting) return;
  NSSet *items = [self itemsShowing:_modelEditor.selection];
  _canvas.selection = items;
  /* The item itself, not the box an attribute is in: its row. */
  MBSelection *shown = _modelEditor.selection;
  if (items.count && self.view.window && !self.view.isHiddenOrHasHiddenAncestor)
    [_canvas scrollItemToVisible:[items containsObject:shown] ? shown : items.anyObject];
  [self showStatus];
}

#pragma mark - The selection, both ways

/* What shows the editor's selection on the canvas: an entity's box; an
   attribute's row and its box (which a drag of it moves); a
   relationship's line. */
- (NSSet *)itemsShowing:(MBSelection *)selection
{
  if (!selection || !_diagram) return [NSSet set];
  switch (selection.kind) {
    case MBSelectionEntity:
      return [_diagram entityNamed:selection.entityName] ? [NSSet setWithObject:selection] : [NSSet set];
    case MBSelectionAttribute: {
      MBDiagramEntity *box = [_diagram entityOfItem:selection];
      return box ? [NSSet setWithObjects:box.item, selection, nil] : [NSSet set];
    }
    case MBSelectionRelationship:
      return [_diagram linkOfRelationshipItem:selection] ? [NSSet setWithObject:selection] : [NSSet set];
    default:
      return [NSSet set];
  }
}

static NSArray *MBSortedItems(NSArray *items)
{
  return [items sortedArrayUsingDescriptors:@[
      [NSSortDescriptor sortDescriptorWithKey:@"entityName" ascending:YES],
      [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]];
}

/* The editor's selection for what is picked on the canvas: an attribute
   or relationship picked, else an entity -- the one selected already, when
   it is among them. */
- (MBSelection *)selectionPicking:(NSSet *)items
{
  MBSelection *current = _modelEditor.selection;
  NSMutableArray *entities = [NSMutableArray array], *parts = [NSMutableArray array];
  for (MBSelection *item in items)
    [(item.kind == MBSelectionEntity ? entities : parts) addObject:item];
  NSArray *candidates = parts.count ? parts : entities;
  if (!candidates.count) return nil;
  if ([candidates containsObject:current]) return current;
  return MBSortedItems(candidates).firstObject;
}

#pragma mark - The canvas's data source

- (NSRect)diagramBoundsForCanvas:(DKCanvasView *)canvas
{
  (void)canvas;
  return _diagram ? _diagram.bounds : NSMakeRect(0, 0, 400, 300);
}

- (void)canvas:(DKCanvasView *)canvas drawInRect:(NSRect)rect surface:(id<DKSurface>)surface state:(DKDrawingState *)state
{
  (void)canvas;
  [_diagram drawInRect:rect surface:surface state:state];
}

- (id)canvas:(DKCanvasView *)canvas itemAtPoint:(NSPoint)point
{
  (void)canvas;
  return [_diagram itemAtPoint:point];
}

- (NSArray *)canvas:(DKCanvasView *)canvas itemsInRect:(NSRect)rect
{
  (void)canvas;
  return _diagram ? [_diagram entitiesInRect:rect] : @[];
}

- (NSRect)canvas:(DKCanvasView *)canvas frameOfItem:(id)item
{
  (void)canvas;
  return [_diagram frameOfItem:item];
}

/* Boxes move; an attribute's row and a line do not, by themselves. */
- (BOOL)canvas:(DKCanvasView *)canvas canMoveItem:(id)item
{
  (void)canvas;
  return MBKindOf(item) == MBSelectionEntity;
}

#pragma mark - The canvas's delegate

/* A press on an attribute picks it and its box, so that a drag from it
   moves the box. */
- (NSSet *)canvas:(DKCanvasView *)canvas selectionForPressOnItem:(id)item extending:(BOOL)extend
{
  (void)canvas;
  if (extend || MBKindOf(item) != MBSelectionAttribute) return nil;
  MBDiagramEntity *box = [_diagram entityOfItem:item];
  return box ? [NSSet setWithObjects:box.item, item, nil] : nil;
}

- (void)canvasSelectionDidChange:(DKCanvasView *)canvas
{
  _selecting = YES;
  _modelEditor.selection = [self selectionPicking:canvas.selection];
  _selecting = NO;
  [self showStatus];
}

- (void)canvas:(DKCanvasView *)canvas moveItems:(NSArray *)items by:(NSSize)delta
{
  (void)canvas;
  NSMutableOrderedSet *names = [NSMutableOrderedSet orderedSet];
  for (MBSelection *item in items) {
    MBDiagramEntity *box = [_diagram entityOfItem:item];
    if (box) [names addObject:box.name];
  }
  if (!names.count) return;
  [_diagram moveEntities:names.array by:delta];
  [self placeEntitiesNamed:names.array action:names.count == 1 ? @"Move Entity" : @"Move Entities"];
}

/* Where the diagram has the named boxes, given to the model: one undo
   step, which the diagram, having it already, is not made again for. */
- (void)placeEntitiesNamed:(NSArray *)names action:(NSString *)action
{
  NSDictionary *layouts = [[_diagram layouts] dictionaryWithValuesForKeys:names];
  _placing = YES;
  [_modelEditor beginEdit:action];
  [_modelEditor placeEntities:layouts];
  [_modelEditor endEdit];
  _placing = NO;
  [_canvas reloadData];
}

/* Where the event being handled is, on the canvas; its visible middle
   without one. */
- (NSPoint)eventPoint
{
  NSEvent *event = [NSApp currentEvent];
  if (event && event.window == _canvas.window && event.type != NSEventTypeKeyDown)
    return [_canvas convertPoint:event.locationInWindow fromView:nil];
  NSRect visible = _canvas.visibleRect;
  return NSMakePoint(NSMidX(visible), NSMidY(visible));
}

- (void)canvas:(DKCanvasView *)canvas doubleClickedItem:(id)item
{
  (void)canvas;
  if (!item) {
    [self addEntityAtPoint:[self eventPoint]];
    return;
  }
  if (MBKindOf(item) == MBSelectionEntity) [self beginRenamingEntityNamed:((MBSelection *)item).entityName];
}

- (NSMenu *)canvas:(DKCanvasView *)canvas menuForItem:(id)item
{
  (void)canvas;
  _menuPoint = [self eventPoint];
  MBSelectionKind kind = MBKindOf(item);
  NSMenu *source = !item ? _canvasMenu
                 : kind == MBSelectionEntity ? _entityMenu
                 : kind == MBSelectionAttribute ? _attributeMenu
                 : kind == MBSelectionRelationship ? _relationshipMenu : nil;
  if (!source) return nil;
  /* A copy each time: the XIB's menu is the pattern, and stays out of the
     menu tracking. */
  NSMenu *menu = [[NSMenu alloc] initWithTitle:source.title];
  for (NSMenuItem *menuItem in source.itemArray) [menu addItem:[menuItem copy]];
  return menu;
}

#pragma mark - Renaming in place, adding

- (void)beginRenamingEntityNamed:(NSString *)name
{
  if (![_diagram entityNamed:name]) return;
  [_canvas editTextOfItem:[MBSelection entityNamed:name] text:name
                   inRect:[_diagram nameRectOfEntityNamed:name] font:[MBDiagram nameFont]];
}

- (void)canvas:(DKCanvasView *)canvas didEditTextOfItem:(id)item text:(NSString *)text
{
  (void)canvas;
  MBSelection *selection = item;
  if (selection.kind != MBSelectionEntity) return;
  NSString *name = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (!name.length || [name isEqualToString:selection.entityName]) return;
  MBEntityEditor *editor = [MBEntityEditor editorForEntityNamed:selection.entityName modelEditor:_modelEditor];
  id value = name;
  NSError *error = nil;
  if (![editor validateValue:&value forKey:@"name" error:&error]) {
    MBPresentModelError(error, @"Cannot rename the entity");
    return;
  }
  [_modelEditor beginEdit:@"Rename"];
  editor.name = value;
  [_modelEditor endEdit];
}

- (NSString *)addEntityAtPoint:(NSPoint)point
{
  if (!_modelEditor) return nil;
  NSString *name = [_modelEditor addEntityPlaced:[MBDiagram layoutOfNewBoxAt:point]];
  if (name) _modelEditor.selection = [MBSelection entityNamed:name];
  return name;
}

#pragma mark - What the status line says

- (NSString *)descriptionOfItem:(MBSelection *)item
{
  NSEntityDescription *entity = item.entityName ? _modelEditor.model.entitiesByName[item.entityName] : nil;
  if (!entity) return nil;
  switch (item.kind) {
    case MBSelectionEntity: {
      NSUInteger attributes = 0, relationships = 0;
      for (NSPropertyDescription *property in [CDModelCompiler declaredPropertiesOfEntity:entity]) {
        if ([property isKindOfClass:[NSAttributeDescription class]]) attributes++;
        else if ([property isKindOfClass:[NSRelationshipDescription class]]) relationships++;
      }
      NSMutableString *text = [NSMutableString stringWithFormat:@"%@: %@, %@", entity.name,
          MBCount(attributes, @"attribute", @"attributes"), MBCount(relationships, @"relationship", @"relationships")];
      if (entity.superentity) [text appendFormat:@", a kind of %@", entity.superentity.name];
      if (entity.isAbstract) [text appendString:@", abstract"];
      return text;
    }
    case MBSelectionAttribute: {
      NSAttributeDescription *attribute = entity.attributesByName[item.name];
      return attribute ? [NSString stringWithFormat:@"%@.%@", entity.name, MBDiagramTextOfAttribute(attribute)] : nil;
    }
    case MBSelectionRelationship: {
      NSRelationshipDescription *relationship = entity.relationshipsByName[item.name];
      if (!relationship) return nil;
      NSRelationshipDescription *inverse = relationship.inverseRelationship;
      NSMutableString *text = [NSMutableString stringWithFormat:@"%@.%@ → %@, %@", entity.name, relationship.name,
          relationship.destinationEntity.name, MBMultiplicityOfRelationship(relationship)];
      if (inverse) [text appendFormat:@"; inverse %@.%@", inverse.entity.name, inverse.name];
      else [text appendString:@"; no inverse"];
      if (relationship.deleteRule == NSCascadeDeleteRule) [text appendString:@"; deletes cascade"];
      return text;
    }
    default:
      return nil;
  }
}

- (void)showStatus
{
  if (!_statusLabel) return;
  NSUInteger boxes = 0;
  for (MBSelection *item in _canvas.selection)
    if (item.kind == MBSelectionEntity) boxes++;
  NSString *description = [self descriptionOfItem:_modelEditor.selection];
  if (boxes > 1) {
    _statusLabel.stringValue = [NSString stringWithFormat:@"%@ selected", MBCount(boxes, @"entity", @"entities")];
  } else if (description && _canvas.selection.count) {
    _statusLabel.stringValue = description;
  } else if (_diagram) {
    NSUInteger associations = 0, generalizations = 0;
    for (MBDiagramLink *link in _diagram.links) {
      if (link.kind == MBDiagramAssociation) associations++;
      else generalizations++;
    }
    NSString *text = [NSString stringWithFormat:@"%@, %@", MBCount(_diagram.entities.count, @"entity", @"entities"),
                      MBCount(associations, @"association", @"associations")];
    if (generalizations) text = [text stringByAppendingFormat:@", %@", MBCount(generalizations, @"parent", @"parents")];
    _statusLabel.stringValue = text;
  } else {
    _statusLabel.stringValue = @"";
  }
}

#pragma mark - Actions

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
  SEL action = item.action;
  if (sel_isEqual(action, @selector(renameEntity:)))
    return _modelEditor.selection.kind == MBSelectionEntity && [_diagram entityNamed:_modelEditor.selection.entityName];
  if (sel_isEqual(action, @selector(arrange:)) || sel_isEqual(action, @selector(exportPDF:)) ||
      sel_isEqual(action, @selector(exportPNG:)) || sel_isEqual(action, @selector(exportSVG:)))
    return _diagram.entities.count > 0;
  return YES;
}

- (IBAction)arrange:(id)sender
{
  (void)sender;
  if (!_diagram.entities.count) return;
  [_diagram arrange];
  [self placeEntitiesNamed:[_diagram.entities valueForKey:@"name"] action:@"Arrange Entities"];
  [_canvas zoomToFit:nil];
}

- (IBAction)renameEntity:(id)sender
{
  (void)sender;
  if (_modelEditor.selection.kind == MBSelectionEntity)
    [self beginRenamingEntityNamed:_modelEditor.selection.entityName];
}

- (IBAction)addEntityHere:(id)sender
{
  (void)sender;
  [self addEntityAtPoint:_menuPoint];
}

- (NSString *)exportName
{
  NSDocument *document = [self.view.window.windowController document];
  NSString *name = [document.displayName stringByDeletingPathExtension];
  return name.length ? name : @"Model";
}

- (void)export:(NSData *)data extension:(NSString *)extension
{
  if (!data) {
    NSBeep();
    return;
  }
  NSSavePanel *panel = [NSSavePanel savePanel];
  panel.nameFieldStringValue = [[self exportName] stringByAppendingPathExtension:extension];
  if ([panel runModal] != NSModalResponseOK || !panel.URL) return;
  NSError *error = nil;
  if (![data writeToURL:panel.URL options:NSDataWritingAtomic error:&error]) [[NSAlert alertWithError:error] runModal];
}

- (IBAction)exportPDF:(id)sender
{
  (void)sender;
  [self export:[_canvas PDFData] extension:@"pdf"];
}

- (IBAction)exportPNG:(id)sender
{
  (void)sender;
  [self export:[_canvas PNGDataAtScale:2] extension:@"png"];
}

- (IBAction)exportSVG:(id)sender
{
  (void)sender;
  [self export:[[_canvas SVGString] dataUsingEncoding:NSUTF8StringEncoding] extension:@"svg"];
}

@end
