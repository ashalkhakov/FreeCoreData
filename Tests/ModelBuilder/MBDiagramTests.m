/* The graph: a model version's UML class diagram (MBDiagram), and the
   window's Editor Style "Graph" (MBDiagramViewController, MBDiagram.xib).

   MBDiagramTests, without a window: the boxes and lines made from the
   model (an inverse pair one line, its ends' roles and multiplicities; a
   relationship with no inverse an arrow; a cascade a composition's
   diamond; a parent a generalization's triangle; a relationship to its
   own entity a loop), laid out in layers, placed where the model's
   <elements> put them (and where they do not, laid out), moved, hit and
   drawn (as SVG); and the model editor's geometry, placed as an undo step
   and kept as none.

   MBDiagramWindowTests, in the window: the graph loaded from its XIB and
   connected, switched to and from by the bar and the Model menu; the
   selection the same on the canvas and everywhere else; a move one undo
   step, kept in the file; an entity added where a double-click is,
   renamed in place, deleted with the Delete key.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license. */
#import <XCTest/XCTest.h>
#import <AppKit/AppKit.h>
#import <CoreData/CoreData.h>
#import <DiagramKit/DiagramKit.h>
#import <DiagramKitUI/DiagramKitUI.h>
#import <objc/runtime.h>
#import "MBDocument.h"
#import "MBModelEditor.h"
#import "MBDiagram.h"
#import "MBDiagramViewController.h"
#import "MBWindowController.h"
#import "MBDetailViewController.h"
#import "CDModelCompiler.h"

static NSString *const MBDiagramTestModelXML =
@"<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
@"<model type=\"com.apple.IDECoreDataModeler.DataModel\" documentVersion=\"1.0\" sourceLanguage=\"Objective-C\">\n"
@"  <entity name=\"Thing\" representedClassName=\"NSManagedObject\" isAbstract=\"YES\" syncable=\"YES\">\n"
@"    <attribute name=\"aString\" optional=\"YES\" attributeType=\"String\"/>\n"
@"    <attribute name=\"bInt\" attributeType=\"Integer 32\" defaultValueString=\"0\" usesScalarValueType=\"YES\"/>\n"
@"    <relationship name=\"others\" optional=\"YES\" toMany=\"YES\" deletionRule=\"Cascade\" destinationEntity=\"Other\" inverseName=\"thing\" inverseEntity=\"Other\"/>\n"
@"  </entity>\n"
@"  <entity name=\"Special\" representedClassName=\"NSManagedObject\" parentEntity=\"Thing\" syncable=\"YES\">\n"
@"    <attribute name=\"extra\" optional=\"YES\" attributeType=\"Date\"/>\n"
@"  </entity>\n"
@"  <entity name=\"Other\" representedClassName=\"NSManagedObject\" syncable=\"YES\">\n"
@"    <attribute name=\"tag\" optional=\"YES\" attributeType=\"String\"/>\n"
@"    <relationship name=\"thing\" optional=\"YES\" maxCount=\"1\" deletionRule=\"Nullify\" destinationEntity=\"Thing\" inverseName=\"others\" inverseEntity=\"Thing\"/>\n"
@"    <relationship name=\"sibling\" optional=\"YES\" maxCount=\"1\" deletionRule=\"Nullify\" destinationEntity=\"Other\"/>\n"
@"    <relationship name=\"labels\" toMany=\"YES\" minCount=\"1\" maxCount=\"5\" ordered=\"YES\" deletionRule=\"Nullify\" destinationEntity=\"Label\"/>\n"
@"  </entity>\n"
@"  <entity name=\"Label\" representedClassName=\"NSManagedObject\" syncable=\"YES\">\n"
@"    <attribute name=\"text\" attributeType=\"String\"/>\n"
@"  </entity>\n"
@"</model>\n";

static MBSelection *MBAttributeItem(NSString *entity, NSString *name)
{
  return [MBSelection selectionOfKind:MBSelectionAttribute entityName:entity name:name configurationName:nil];
}

static MBSelection *MBRelationshipItem(NSString *entity, NSString *name)
{
  return [MBSelection selectionOfKind:MBSelectionRelationship entityName:entity name:name configurationName:nil];
}

static NSPoint MBMiddle(NSRect rect)
{
  return NSMakePoint(NSMidX(rect), NSMidY(rect));
}

/* A point on the route, @a distance along it from its start (from its end,
   when @a fromEnd). */
static NSPoint MBAlong(NSArray<NSValue *> *route, double distance, BOOL fromEnd)
{
  NSArray *points = fromEnd ? [[route reverseObjectEnumerator] allObjects] : route;
  for (NSUInteger i = 0; i + 1 < points.count; i++) {
    NSPoint a = [points[i] pointValue], b = [points[i + 1] pointValue];
    double length = hypot(b.x - a.x, b.y - a.y);
    if (length >= distance && length > 0)
      return NSMakePoint(a.x + (b.x - a.x) * distance / length, a.y + (b.y - a.y) * distance / length);
    distance -= length;
  }
  return [points.lastObject pointValue];
}

static BOOL MBOverlap(NSArray<MBDiagramEntity *> *boxes)
{
  for (NSUInteger i = 0; i < boxes.count; i++)
    for (NSUInteger j = i + 1; j < boxes.count; j++)
      if (NSIntersectsRect(boxes[i].frame, boxes[j].frame)) return YES;
  return NO;
}

@interface MBDiagramTests : XCTestCase
@end

@implementation MBDiagramTests {
  NSManagedObjectModel *_model;
}

- (void)setUp
{
  [super setUp];
  NSError *error = nil;
  _model = [CDModelCompiler compileModelContentsXML:MBDiagramTestModelXML error:&error];
  XCTAssertNotNil(_model, @"%@", error);
}

- (id<DKSurface>)measure
{
  return [[DKSVGSurface alloc] initWithSize:NSMakeSize(100, 100)];
}

- (MBDiagram *)diagram
{
  return [[MBDiagram alloc] initWithModel:_model measure:[self measure]];
}

- (MBDiagramLink *)linkOf:(MBDiagram *)diagram from:(NSString *)from to:(NSString *)to kind:(MBDiagramLinkKind)kind
{
  for (MBDiagramLink *link in diagram.links)
    if (link.kind == kind && [link.from isEqualToString:from] && [link.to isEqualToString:to]) return link;
  return nil;
}

- (void)testBoxesAndTheirRows
{
  MBDiagram *diagram = [self diagram];
  XCTAssertEqualObjects([diagram.entities valueForKey:@"name"], (@[ @"Label", @"Other", @"Special", @"Thing" ]));
  XCTAssertEqualObjects([[diagram entityNamed:@"Special"].attributes valueForKey:@"name"], @[ @"extra" ],
                        @"its own attributes: the inherited ones are its parent's box's");
  NSEntityDescription *thing = _model.entitiesByName[@"Thing"];
  XCTAssertEqualObjects(MBDiagramTextOfAttribute(thing.attributesByName[@"aString"]), @"aString : String [0..1]");
  XCTAssertEqualObjects(MBDiagramTextOfAttribute(thing.attributesByName[@"bInt"]), @"bInt : Integer 32",
                        @"a required attribute: no multiplicity, UML's 1");
}

- (void)testMultiplicities
{
  NSEntityDescription *other = _model.entitiesByName[@"Other"], *thing = _model.entitiesByName[@"Thing"];
  XCTAssertEqualObjects(MBMultiplicityOfRelationship(other.relationshipsByName[@"thing"]), @"0..1");
  XCTAssertEqualObjects(MBMultiplicityOfRelationship(thing.relationshipsByName[@"others"]), @"*");
  XCTAssertEqualObjects(MBMultiplicityOfRelationship(other.relationshipsByName[@"labels"]), @"1..5 {ordered}");
  NSRelationshipDescription *required = [[NSRelationshipDescription alloc] init];
  required.optional = NO;
  required.maxCount = 1;
  XCTAssertEqualObjects(MBMultiplicityOfRelationship(required), @"1");
  required.maxCount = 0;
  XCTAssertEqualObjects(MBMultiplicityOfRelationship(required), @"1..*");
}

- (void)testAssociationsAndGeneralizations
{
  MBDiagram *diagram = [self diagram];
  /* others <-> thing: one line, from the entity declaring the first of the pair */
  MBDiagramLink *pair = [self linkOf:diagram from:@"Other" to:@"Thing" kind:MBDiagramAssociation]
                     ?: [self linkOf:diagram from:@"Thing" to:@"Other" kind:MBDiagramAssociation];
  XCTAssertNotNil(pair);
  NSUInteger pairs = 0;
  for (MBDiagramLink *link in diagram.links)
    if (link.kind == MBDiagramAssociation &&
        [[NSSet setWithObjects:link.from, link.to, nil] isEqualToSet:[NSSet setWithObjects:@"Thing", @"Other", nil]])
      pairs++;
  XCTAssertEqual(pairs, 1u, @"an inverse pair is one line");
  NSRelationshipDescription *others = ((NSEntityDescription *)_model.entitiesByName[@"Thing"]).relationshipsByName[@"others"];
  NSRelationshipDescription *thing = ((NSEntityDescription *)_model.entitiesByName[@"Other"]).relationshipsByName[@"thing"];
  BOOL fromThing = [pair.from isEqualToString:@"Thing"];
  XCTAssertEqual(pair.relationship, fromThing ? others : thing);
  XCTAssertEqual(pair.inverse, fromThing ? thing : others);
  /* Thing's others cascade: Thing is the whole, the diamond at its end. */
  XCTAssertEqual(fromThing ? pair.fromEnd : pair.toEnd, DKEdgeEndFilledDiamond);
  XCTAssertEqual(fromThing ? pair.toEnd : pair.fromEnd, DKEdgeEndNone, @"both ways navigable: no arrowheads");
  XCTAssertEqualObjects(fromThing ? pair.toRole : pair.fromRole, @"others");
  XCTAssertEqualObjects(fromThing ? pair.toMultiplicity : pair.fromMultiplicity, @"*");
  XCTAssertEqualObjects(fromThing ? pair.fromRole : pair.toRole, @"thing");
  XCTAssertEqualObjects(fromThing ? pair.fromMultiplicity : pair.toMultiplicity, @"0..1");

  MBDiagramLink *labels = [self linkOf:diagram from:@"Other" to:@"Label" kind:MBDiagramAssociation];
  XCTAssertNil(labels.inverse);
  XCTAssertEqual(labels.toEnd, DKEdgeEndOpenArrow, @"no inverse: navigable one way");
  XCTAssertNil(labels.fromRole);

  MBDiagramLink *sibling = [self linkOf:diagram from:@"Other" to:@"Other" kind:MBDiagramAssociation];
  XCTAssertNotNil(sibling, @"a relationship to its own entity");
  XCTAssertGreaterThanOrEqual(sibling.route.count, 4u, @"a loop");

  MBDiagramLink *parent = [self linkOf:diagram from:@"Special" to:@"Thing" kind:MBDiagramGeneralization];
  XCTAssertNotNil(parent);
  XCTAssertEqual(parent.toEnd, DKEdgeEndTriangle);
  XCTAssertNil(parent.relationship);
  for (MBDiagramLink *link in diagram.links) XCTAssertGreaterThanOrEqual(link.route.count, 2u, @"every line routed");
}

- (void)testLaidOutInLayers
{
  MBDiagram *diagram = [self diagram];
  XCTAssertFalse(MBOverlap(diagram.entities));
  NSRect thing = [diagram entityNamed:@"Thing"].frame, special = [diagram entityNamed:@"Special"].frame;
  NSRect other = [diagram entityNamed:@"Other"].frame, label = [diagram entityNamed:@"Label"].frame;
  XCTAssertLessThan(NSMaxY(thing), NSMinY(special), @"a parent above its child");
  XCTAssertLessThan(NSMaxY(thing), NSMinY(other), @"the one of a one-to-many above the many");
  XCTAssertLessThan(NSMaxY(other), NSMinY(label));
  XCTAssertTrue(NSContainsRect(diagram.bounds, NSUnionRect(thing, label)));
}

- (void)testPlacedWhereTheModelKeepsThem
{
  MBDiagram *diagram = [self diagram];
  NSDictionary *layouts = @{
    @"Thing" : @{ @"positionX" : @"-63", @"positionY" : @"-18", @"width" : @"128", @"height" : @"89" },
    @"Label" : @{ @"positionX" : @"300", @"positionY" : @"40", @"width" : @"128", @"height" : @"89" },
    @"Other" : @{ @"positionX" : @"300", @"positionY" : @"40", @"width" : @"128", @"height" : @"89" },
  };
  NSArray *laidOut = [diagram applyLayouts:layouts];
  XCTAssertEqualObjects([NSSet setWithArray:laidOut], ([NSSet setWithObjects:@"Other", @"Special", nil]),
                        @"one with no geometry, one where a box before it (by name) already is");
  XCTAssertTrue(NSEqualPoints([diagram entityNamed:@"Thing"].frame.origin, NSMakePoint(-63, -18)),
                @"Xcode's coordinates, negative ones too");
  XCTAssertTrue(NSEqualPoints([diagram entityNamed:@"Label"].frame.origin, NSMakePoint(300, 40)));
  XCTAssertFalse(MBOverlap(diagram.entities));
  XCTAssertLessThanOrEqual(NSMinX(diagram.bounds), -63);

  NSDictionary *kept = [diagram layouts];
  XCTAssertEqualObjects(kept[@"Thing"][@"positionX"], @"-63");
  XCTAssertEqualObjects(kept[@"Thing"][@"positionY"], @"-18");
  XCTAssertEqualObjects(kept[@"Thing"][@"width"], ([NSString stringWithFormat:@"%.0f",
                                                    NSWidth([diagram entityNamed:@"Thing"].frame)]),
                        @"its size the diagram's own");

  MBDiagram *again = [self diagram];
  XCTAssertEqual([again applyLayouts:kept].count, 0u, @"what it kept places every box");
  for (MBDiagramEntity *box in diagram.entities)
    XCTAssertTrue(NSEqualRects(box.frame, [again entityNamed:box.name].frame), @"%@", box.name);
}

- (void)testMoved
{
  MBDiagram *diagram = [self diagram];
  NSRect before = [diagram entityNamed:@"Label"].frame;
  MBDiagramLink *labels = [self linkOf:diagram from:@"Other" to:@"Label" kind:MBDiagramAssociation];
  [diagram moveEntities:@[ @"Label" ] by:NSMakeSize(200, 30)];
  XCTAssertTrue(NSEqualRects([diagram entityNamed:@"Label"].frame, NSOffsetRect(before, 200, 30)));
  XCTAssertTrue(NSPointInRect([labels.route.lastObject pointValue], NSInsetRect([diagram entityNamed:@"Label"].frame, -1, -1)),
                @"its line follows it");
  XCTAssertEqualObjects([diagram layouts][@"Label"][@"positionX"], ([NSString stringWithFormat:@"%.0f", NSMinX(before) + 200]));
}

- (void)testWhatIsWhere
{
  MBDiagram *diagram = [self diagram];
  MBDiagramEntity *thing = [diagram entityNamed:@"Thing"];
  XCTAssertEqualObjects([diagram itemAtPoint:NSMakePoint(NSMidX(thing.frame), NSMinY(thing.frame) + 8)],
                        [MBSelection entityNamed:@"Thing"], @"its header");
  MBSelection *aString = MBAttributeItem(@"Thing", @"aString");
  NSRect row = [diagram frameOfItem:aString];
  XCTAssertTrue(NSContainsRect(thing.frame, row));
  XCTAssertEqualObjects([diagram itemAtPoint:MBMiddle(row)], aString, @"an attribute's row");
  XCTAssertEqual([diagram entityOfItem:aString], thing);

  MBDiagramLink *pair = [diagram linkOfRelationshipItem:MBRelationshipItem(@"Other", @"thing")];
  XCTAssertNotNil(pair);
  XCTAssertEqual(pair, [diagram linkOfRelationshipItem:MBRelationshipItem(@"Thing", @"others")], @"one line");
  /* A relationship's end is at its destination: nearer Other, Thing's others. */
  NSString *nearFrom = pair.inverse.name, *nearTo = pair.relationship.name;
  NSString *fromEntity = pair.inverse.entity.name, *toEntity = pair.relationship.entity.name;
  XCTAssertEqualObjects([diagram itemAtPoint:MBAlong(pair.route, 14, NO)], MBRelationshipItem(fromEntity, nearFrom));
  XCTAssertEqualObjects([diagram itemAtPoint:MBAlong(pair.route, 14, YES)], MBRelationshipItem(toEntity, nearTo));

  NSArray *band = [diagram entitiesInRect:NSInsetRect(thing.frame, 4, 4)];
  XCTAssertEqualObjects(band, @[ [MBSelection entityNamed:@"Thing"] ]);
  XCTAssertNil([diagram itemAtPoint:NSMakePoint(NSMinX(diagram.bounds) + 1, NSMinY(diagram.bounds) + 1)]);
}

- (void)testDrawnAsSVG
{
  MBDiagram *diagram = [self diagram];
  DKSVGSurface *surface = [[DKSVGSurface alloc] initWithBounds:diagram.bounds];
  DKDrawingState *state = [[DKDrawingState alloc] init];
  state.selection = [NSSet setWithObject:MBRelationshipItem(@"Other", @"thing")];
  [diagram drawInRect:diagram.bounds surface:surface state:state];
  NSString *svg = [surface SVGString];
  for (NSString *text in @[ @"Thing", @"Special", @"{abstract}", @"aString : String [0..1]", @"bInt : Integer 32",
                            @"others", @"0..1", @"1..5 {ordered}", @"labels", @"sibling" ])
    XCTAssertTrue([svg rangeOfString:text].location != NSNotFound, @"%@ is drawn", text);
  XCTAssertTrue([svg rangeOfString:DKColorHex(DKColorMake(0.1, 0.45, 0.95, 1))].location != NSNotFound,
                @"the selected relationship's line in the selection's colour");
}

/* The model editor's geometry: placed, one undo step; kept, none. */
- (void)testModelEditorPlacesAndKeeps
{
  NSUndoManager *undo = [[NSUndoManager alloc] init];
  undo.groupsByEvent = NO;
  NSError *error = nil;
  MBModelEditor *editor = [[MBModelEditor alloc] initWithContentsXML:MBDiagramTestModelXML undoManager:undo error:&error];
  XCTAssertNotNil(editor, @"%@", error);
  [editor keepLayouts:@{ @"Thing" : @{ @"positionX" : @"1", @"positionY" : @"2" }, @"Nobody" : @{ @"positionX" : @"3" } }];
  XCTAssertEqualObjects(editor.entityLayouts[@"Thing"][@"positionX"], @"1");
  XCTAssertNil(editor.entityLayouts[@"Nobody"], @"only the model's entities");
  XCTAssertFalse(undo.canUndo, @"keeping is no edit");

  [editor beginEdit:@"Move Entity"];
  [editor placeEntities:@{ @"Thing" : @{ @"positionX" : @"10", @"positionY" : @"20" }, @"Other" : [NSNull null] }];
  [editor endEdit];
  XCTAssertEqualObjects(editor.entityLayouts[@"Thing"][@"positionX"], @"10");
  XCTAssertTrue(undo.canUndo);
  XCTAssertEqualObjects(undo.undoActionName, @"Move Entity");
  [undo undo];
  XCTAssertEqualObjects(editor.entityLayouts[@"Thing"][@"positionX"], @"1");
  [undo redo];
  XCTAssertEqualObjects(editor.entityLayouts[@"Thing"][@"positionY"], @"20");

  NSString *xml = [editor contentsXML:&error];
  XCTAssertTrue([xml rangeOfString:@"<element name=\"Thing\" positionX=\"10\" positionY=\"20\""].location != NSNotFound,
                @"%@", xml);

  NSString *added = [editor addEntityPlaced:[MBDiagram layoutOfNewBoxAt:NSMakePoint(200, 100)]];
  XCTAssertEqualObjects(added, @"Entity");
  XCTAssertEqualObjects(editor.entityLayouts[added][@"positionX"], @"140", @"centred where it was added");
  XCTAssertEqualObjects(editor.entityLayouts[added][@"positionY"], @"84");
  XCTAssertEqualObjects(undo.undoActionName, @"Add Entity");
  [undo undo];
  XCTAssertNil(editor.model.entitiesByName[added]);
  XCTAssertNil(editor.entityLayouts[added], @"one step takes the entity and its place");
  XCTAssertEqualObjects(editor.entityLayouts[@"Thing"][@"positionX"], @"10");
}

@end

#pragma mark - In the window

void MBClickSegment(NSSegmentedControl *control, NSInteger segment);

@interface MBDiagramWindowTests : XCTestCase
@end

@implementation MBDiagramWindowTests {
  NSString *_directory;
  MBDocument *_document;
  MBWindowController *_window;
}

- (void)setUp
{
  [super setUp];
  [NSApplication sharedApplication];
  [[NSUserDefaults standardUserDefaults] removeObjectForKey:MBEditorStyleDefaultsKey];
  _directory = [NSTemporaryDirectory() stringByAppendingPathComponent:
      [NSString stringWithFormat:@"MBDiagramWindowTests-%@", [[NSUUID UUID] UUIDString]]];
  NSString *package = [_directory stringByAppendingPathComponent:@"MBGraph.xcdatamodeld"];
  NSString *version = [package stringByAppendingPathComponent:@"MBGraph.xcdatamodel"];
  [[NSFileManager defaultManager] createDirectoryAtPath:version withIntermediateDirectories:YES
                                             attributes:nil error:NULL];
  [MBDiagramTestModelXML writeToFile:[version stringByAppendingPathComponent:@"contents"]
                          atomically:YES encoding:NSUTF8StringEncoding error:NULL];
  _document = [[MBDocument alloc] init];
  NSError *error = nil;
  XCTAssertTrue([_document readFromURL:[NSURL fileURLWithPath:package] ofType:@"xcdatamodeld" error:&error],
                @"%@", error);
  [_document makeWindowControllers];
  _window = _document.windowControllers.firstObject;
  XCTAssertNotNil([_window window], @"the window loads from its XIB");
  [[_window window] orderFront:nil];
}

- (void)tearDown
{
  [[_window window] orderOut:nil];
  [_document close];
  [[NSFileManager defaultManager] removeItemAtPath:_directory error:NULL];
  [[NSUserDefaults standardUserDefaults] removeObjectForKey:MBEditorStyleDefaultsKey];
  [super tearDown];
}

- (MBModelEditor *)editor { return _document.modelEditor; }
- (MBDiagramViewController *)graph { return _window.diagramController; }
- (DKCanvasView *)canvas { return self.graph.canvas; }

- (void)showGraph
{
  MBClickSegment(_window.editorStyleControl, 1);
  XCTAssertEqual(_window.editorStyle, MBEditorStyleGraph);
}

/* The canvas's own way of telling a press: the selection, then its
   delegate told. */
- (void)pick:(NSSet *)items
{
  self.canvas.selection = items;
  [self.graph canvasSelectionDidChange:self.canvas];
}

/* An item as -itemWithTitle: gives it: an NSMenuItem on macOS, an
   id<NSMenuItem> on GNUstep. */
static BOOL MBSameAction(id item, SEL action)
{
  SEL itemAction = [(NSMenuItem *)item action];
  return itemAction && sel_isEqual(itemAction, action);
}

- (void)testGraphLoadsFromItsXIBConnected
{
  MBDiagramViewController *graph = self.graph;
  XCTAssertNotNil(graph);
  XCTAssertTrue(graph.view.isHidden, @"tables first");
  XCTAssertEqual(_window.editorStyleControl.selectedSegment, 0);
  XCTAssertEqual(graph.view.superview, _window.detailHost);
  XCTAssertNotNil(graph.canvas);
  XCTAssertEqual((id)graph.canvas.dataSource, graph);
  XCTAssertEqual((id)graph.canvas.delegate, graph);
  XCTAssertTrue([graph.canvas.enclosingScrollView isKindOfClass:[NSScrollView class]]);
  XCTAssertNotNil(graph.statusLabel);
  XCTAssertTrue(MBSameAction([graph.entityMenu itemWithTitle:@"Delete Entity"], @selector(removeEntity:)));
  XCTAssertTrue(MBSameAction([graph.entityMenu itemWithTitle:@"Add Attribute"], @selector(addAttribute:)));
  XCTAssertTrue(MBSameAction([graph.entityMenu itemWithTitle:@"Rename"], @selector(renameEntity:)));
  XCTAssertEqual([graph.entityMenu itemWithTitle:@"Rename"].target, graph);
  XCTAssertTrue(MBSameAction([graph.attributeMenu itemWithTitle:@"Delete Attribute"], @selector(removeAttribute:)));
  XCTAssertTrue(MBSameAction([graph.relationshipMenu itemWithTitle:@"Delete Relationship"], @selector(removeRelationship:)));
  XCTAssertTrue(MBSameAction([graph.canvasMenu itemWithTitle:@"Arrange"], @selector(arrange:)));
  XCTAssertEqual([graph.canvasMenu itemWithTitle:@"Zoom to Fit"].target, graph.canvas);
  /* Every toolbar control has its action. */
  for (NSView *view in graph.view.subviews)
    if ([view isKindOfClass:[NSButton class]] && ![view isKindOfClass:[NSPopUpButton class]])
      XCTAssertTrue([(NSButton *)view action] != NULL, @"%@", [(NSButton *)view title]);
  XCTAssertEqual(graph.diagram.entities.count, 4u, @"drawn already, behind the tables");
}

- (void)testStyleFromTheBarAndTheMenu
{
  [self showGraph];
  XCTAssertFalse(self.graph.view.isHidden);
  XCTAssertTrue(_window.detailController.view.isHidden);
  XCTAssertEqual([[NSUserDefaults standardUserDefaults] integerForKey:MBEditorStyleDefaultsKey], MBEditorStyleGraph,
                 @"kept for the next window");

  NSMenuItem *table = [[NSMenuItem alloc] initWithTitle:@"Table" action:@selector(showEditorStyle:) keyEquivalent:@""];
  NSMenuItem *graph = [[NSMenuItem alloc] initWithTitle:@"Graph" action:@selector(showEditorStyle:) keyEquivalent:@""];
  graph.tag = MBEditorStyleGraph;
  XCTAssertTrue([_window validateMenuItem:graph]);
  [_window validateMenuItem:table];
  XCTAssertEqual(graph.state, NSOnState);
  XCTAssertEqual(table.state, NSOffState);
  [_window showEditorStyle:table];
  XCTAssertTrue(self.graph.view.isHidden);
  XCTAssertFalse(_window.detailController.view.isHidden);
  XCTAssertEqual(_window.editorStyleControl.selectedSegment, 0);
}

- (void)testSelectionBothWays
{
  [self showGraph];
  MBSelection *aString = MBAttributeItem(@"Thing", @"aString");
  self.editor.selection = aString;
  XCTAssertEqualObjects(self.canvas.selection, ([NSSet setWithObjects:[MBSelection entityNamed:@"Thing"], aString, nil]),
                        @"an attribute's row, and its box");
  self.editor.selection = MBRelationshipItem(@"Other", @"thing");
  XCTAssertEqualObjects(self.canvas.selection, [NSSet setWithObject:MBRelationshipItem(@"Other", @"thing")]);

  [self pick:[NSSet setWithObject:[MBSelection entityNamed:@"Label"]]];
  XCTAssertEqualObjects(self.editor.selection, [MBSelection entityNamed:@"Label"]);
  XCTAssertEqualObjects(self.graph.statusLabel.stringValue, @"Label: 1 attribute, 0 relationships");
  NSSet *pressed = [self.graph canvas:self.canvas selectionForPressOnItem:MBAttributeItem(@"Other", @"tag") extending:NO];
  XCTAssertEqualObjects(pressed, ([NSSet setWithObjects:[MBSelection entityNamed:@"Other"], MBAttributeItem(@"Other", @"tag"), nil]),
                        @"a press on a row takes its box, for a drag");
  [self pick:pressed];
  XCTAssertEqualObjects(self.editor.selection, MBAttributeItem(@"Other", @"tag"));
  XCTAssertEqualObjects(self.graph.statusLabel.stringValue, @"Other.tag : String [0..1]");
  [self pick:[NSSet setWithObjects:[MBSelection entityNamed:@"Label"], [MBSelection entityNamed:@"Thing"], nil]];
  XCTAssertEqualObjects(self.editor.selection, [MBSelection entityNamed:@"Label"], @"of a band, the first");
  XCTAssertEqual(self.canvas.selection.count, 2u, @"and the band kept");
}

- (void)testAMoveIsOneUndoStepKeptInTheFile
{
  [self showGraph];
  MBDiagramViewController *graph = self.graph;
  NSRect before = [graph.diagram entityNamed:@"Other"].frame;
  NSString *kept = self.editor.entityLayouts[@"Other"][@"positionX"];
  XCTAssertNotNil(kept, @"the boxes the graph laid out are kept, for the file");
  XCTAssertFalse(_document.isDocumentEdited, @"and that is no edit");

  XCTAssertTrue([graph canvas:self.canvas canMoveItem:[MBSelection entityNamed:@"Other"]]);
  XCTAssertFalse([graph canvas:self.canvas canMoveItem:MBRelationshipItem(@"Other", @"thing")]);
  [graph canvas:self.canvas moveItems:@[ [MBSelection entityNamed:@"Other"], MBAttributeItem(@"Other", @"tag") ]
             by:NSMakeSize(30, 40)];
  XCTAssertTrue(NSEqualRects([graph.diagram entityNamed:@"Other"].frame, NSOffsetRect(before, 30, 40)));
  XCTAssertEqualObjects(self.editor.entityLayouts[@"Other"][@"positionX"],
                        ([NSString stringWithFormat:@"%.0f", NSMinX(before) + 30]));
  XCTAssertTrue(_document.isDocumentEdited);
  XCTAssertEqualObjects(_document.undoManager.undoActionName, @"Move Entity");

  [_document.undoManager undo];
  XCTAssertEqualObjects(self.editor.entityLayouts[@"Other"][@"positionX"], kept);
  XCTAssertTrue(NSEqualRects([graph.diagram entityNamed:@"Other"].frame, before), @"the box back where it was");
  [_document.undoManager redo];
  XCTAssertTrue(NSEqualRects([graph.diagram entityNamed:@"Other"].frame, NSOffsetRect(before, 30, 40)));

  NSError *error = nil;
  NSString *xml = [self.editor contentsXML:&error];
  NSString *element = [NSString stringWithFormat:@"<element name=\"Other\" positionX=\"%.0f\" positionY=\"%.0f\"",
                       NSMinX(before) + 30, NSMinY(before) + 40];
  XCTAssertTrue([xml rangeOfString:element].location != NSNotFound, @"%@", xml);
}

- (void)testArrangeIsOneUndoStep
{
  [self showGraph];
  [self.graph canvas:self.canvas moveItems:@[ [MBSelection entityNamed:@"Label"] ] by:NSMakeSize(500, 0)];
  NSDictionary *moved = [self.graph.diagram layouts];
  [self.graph arrange:nil];
  XCTAssertNotEqualObjects([self.graph.diagram layouts][@"Label"], moved[@"Label"]);
  XCTAssertEqualObjects(_document.undoManager.undoActionName, @"Arrange Entities");
  [_document.undoManager undo];
  XCTAssertEqualObjects([self.graph.diagram layouts], moved);
}

- (void)testAddRenameAndDelete
{
  [self showGraph];
  MBDiagramViewController *graph = self.graph;
  NSString *name = [graph addEntityAtPoint:NSMakePoint(700, 500)];
  XCTAssertEqualObjects(name, @"Entity");
  XCTAssertEqualObjects(self.editor.selection, [MBSelection entityNamed:@"Entity"]);
  NSRect frame = [graph.diagram entityNamed:@"Entity"].frame;
  XCTAssertTrue(NSPointInRect(NSMakePoint(700, 500), frame), @"where the double-click was");
  XCTAssertEqualObjects(self.canvas.selection, [NSSet setWithObject:[MBSelection entityNamed:@"Entity"]]);

  [graph canvas:self.canvas didEditTextOfItem:[MBSelection entityNamed:@"Entity"] text:@"Bucket "];
  XCTAssertNotNil(self.editor.model.entitiesByName[@"Bucket"], @"renamed in place");
  XCTAssertTrue(NSEqualPoints([graph.diagram entityNamed:@"Bucket"].frame.origin, frame.origin), @"where it was");
  XCTAssertEqualObjects(self.editor.selection, [MBSelection entityNamed:@"Bucket"]);

  self.editor.selection = MBAttributeItem(@"Other", @"tag");
  [_window delete:nil];
  XCTAssertNil(((NSEntityDescription *)self.editor.model.entitiesByName[@"Other"]).attributesByName[@"tag"], @"Delete: the attribute");
  self.editor.selection = MBRelationshipItem(@"Other", @"sibling");
  [_window delete:nil];
  XCTAssertNil(((NSEntityDescription *)self.editor.model.entitiesByName[@"Other"]).relationshipsByName[@"sibling"]);
  XCTAssertNil([graph.diagram linkOfRelationshipItem:MBRelationshipItem(@"Other", @"sibling")], @"and its line");
  self.editor.selection = [MBSelection entityNamed:@"Bucket"];
  [_window delete:nil];
  XCTAssertNil(self.editor.model.entitiesByName[@"Bucket"]);
  XCTAssertNil([graph.diagram entityNamed:@"Bucket"]);

  [_document.undoManager undo];
  XCTAssertNotNil([graph.diagram entityNamed:@"Bucket"], @"undone, it is back");
}

@end

