/* ModelBuilder — a model version's UML class diagram (DiagramKit's
   drawing, layouts and routing), as Xcode's model editor drew its graph:
   each entity a class's box, its name over its attributes ("name : Type",
   "[0..1]" when optional, "/" before a derived one, "{abstract}" under an
   abstract entity's name); each relationship an association between two
   boxes, an inverse pair one line, its role names and multiplicities at
   the ends ("*", "0..1", "1..*", "{ordered}"), an open arrowhead where it
   is navigable one way only and a filled diamond at the end whose delete
   rule cascades (a composition); each parent entity a generalization, a
   hollow triangle at the parent.  Lines are routed at right angles around
   the other boxes.

   Where a box is is the model's <elements> geometry (MBModelEditor's
   entityLayouts): -applyLayouts: places the entities that have some, and
   lays out those that have none; -layouts is where each is now, to be
   kept.  What is selected is an MBSelection: an entity (its box's
   header), an attribute (its row) or a relationship (its line, or its
   role's name).  It draws through DKSurface alone, so the canvas, an
   export and a print are one drawing, and a test draws it as SVG.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license. */
#pragma once
#import <Foundation/Foundation.h>
#import <CoreData/CoreData.h>
#import <DiagramKit/DiagramKit.h>
#import "MBModelEditor.h"

NS_ASSUME_NONNULL_BEGIN

/* An entity's box. */
@interface MBDiagramEntity : NSObject
@property (nonatomic, readonly) NSEntityDescription *entity;
@property (nonatomic, readonly, copy) NSString *name;
/* What selects it: [MBSelection entityNamed:name]. */
@property (nonatomic, readonly) MBSelection *item;
/* Its attributes, as drawn (those it declares, not those inherited). */
@property (nonatomic, readonly, copy) NSArray<NSAttributeDescription *> *attributes;
@property (nonatomic) NSRect frame;
@end

typedef NS_ENUM(NSInteger, MBDiagramLinkKind) {
  MBDiagramAssociation,     /* a relationship, and its inverse */
  MBDiagramGeneralization   /* an entity to its parent */
};

/* A line between two boxes. */
@interface MBDiagramLink : NSObject
@property (nonatomic, readonly) MBDiagramLinkKind kind;
/* An association: the relationship's entity and its destination; a
   generalization: the entity and its parent. */
@property (nonatomic, readonly, copy) NSString *from;
@property (nonatomic, readonly, copy) NSString *to;
/* An association's relationship (from's, to to), and its inverse (to's,
   back) when the two are each other's; nil for a generalization. */
@property (nonatomic, readonly, nullable) NSRelationshipDescription *relationship;
@property (nonatomic, readonly, nullable) NSRelationshipDescription *inverse;
@property (nonatomic, readonly) DKEdgeEnd fromEnd;
@property (nonatomic, readonly) DKEdgeEnd toEnd;
/* What its ends say: the role's name and multiplicity at the end it
   reaches -- the relationship's at to, the inverse's at from. */
@property (nonatomic, readonly, copy, nullable) NSString *toRole;
@property (nonatomic, readonly, copy, nullable) NSString *toMultiplicity;
@property (nonatomic, readonly, copy, nullable) NSString *fromRole;
@property (nonatomic, readonly, copy, nullable) NSString *fromMultiplicity;
@property (nonatomic, copy) NSArray<NSValue *> *route;
@end

/* A relationship's multiplicity, as UML writes it: "1", "0..1", "*",
   "1..*", "2..5"; " {ordered}" after an ordered one. */
NSString *MBMultiplicityOfRelationship(NSRelationshipDescription *relationship);
/* An attribute's row: "name : Type", "/" before a derived one's name,
   " [0..1]" after an optional one's. */
NSString *MBDiagramTextOfAttribute(NSAttributeDescription *attribute);

@interface MBDiagram : NSObject

/* @a model's diagram, its boxes measured by @a surface (its text's sizes)
   and placed as -applyLayouts: places them: where @a layouts put them,
   those it has nothing for laid out (every box, with none). */
- (instancetype)initWithModel:(NSManagedObjectModel *)model
                      measure:(id<DKSurface>)surface
                      layouts:(nullable NSDictionary<NSString *, NSDictionary *> *)layouts;
/* The same, made again after an edit: a line of @a earlier (the diagram
   before it) kept as it was where both its boxes are where they were and
   it passes through no box -- routing is what a diagram costs, and an edit
   moves few boxes, if any. */
- (instancetype)initWithModel:(NSManagedObjectModel *)model
                      measure:(id<DKSurface>)surface
                      layouts:(nullable NSDictionary<NSString *, NSDictionary *> *)layouts
                    following:(nullable MBDiagram *)earlier;
/* The same, every box laid out. */
- (instancetype)initWithModel:(NSManagedObjectModel *)model measure:(id<DKSurface>)surface;

/* The boxes the last placing laid out: those the layouts had nothing (or
   nothing usable) for. */
@property (nonatomic, readonly, copy) NSArray<NSString *> *laidOut;

@property (nonatomic, readonly, copy) NSArray<MBDiagramEntity *> *entities;
@property (nonatomic, readonly, copy) NSArray<MBDiagramLink *> *links;
- (nullable MBDiagramEntity *)entityNamed:(NSString *)name;

/* All of it, a margin around. */
@property (nonatomic, readonly) NSRect bounds;

/* The boxes laid out again (in layers: parents above their children, the
   one end of a one-to-many above the many), their lines routed. */
- (void)arrange;
/* Where a new entity's box goes when it is added at @a point: centred
   there, in the model's <elements> terms (as -layouts gives them). */
+ (NSDictionary *)layoutOfNewBoxAt:(NSPoint)point;
/* The named boxes moved by @a delta, their lines kept (their bends) or
   routed again. */
- (void)moveEntities:(NSArray<NSString *> *)names by:(NSSize)delta;

/* Where each box is, as the model's <elements> have it: entity name ->
   {"positionX", "positionY", "width", "height"}, whole points. */
- (NSDictionary<NSString *, NSDictionary *> *)layouts;
/* The boxes placed where @a layouts put them; those it has nothing for,
   or that it puts where a box before them already is (a file whose
   entities were all written at 0,0), laid out near what they are linked
   to -- every box, when none is placed.  The names of the boxes laid out. */
- (NSArray<NSString *> *)applyLayouts:(NSDictionary<NSString *, NSDictionary *> *)layouts;

/* What is at the point: an entity where its box's header (or below its
   rows) is, an attribute where its row is; else a relationship where its
   role's name is, or within a few points of its line (of an inverse
   pair, the one whose end is nearer).  Boxes are over lines. */
- (nullable MBSelection *)itemAtPoint:(NSPoint)point;
/* The entities whose boxes the rectangle touches. */
- (NSArray<MBSelection *> *)entitiesInRect:(NSRect)rect;
/* The box an item is in (an entity's, an attribute's); nil for a
   relationship. */
- (nullable MBDiagramEntity *)entityOfItem:(MBSelection *)item;
/* The line a relationship is drawn as. */
- (nullable MBDiagramLink *)linkOfRelationshipItem:(MBSelection *)item;
/* Where an item is: its box, its row, its line's bounds; NSZeroRect when
   it is not drawn. */
- (NSRect)frameOfItem:(MBSelection *)item;
/* Where an entity's name is set, for it to be edited in place. */
- (NSRect)nameRectOfEntityNamed:(NSString *)name;
/* The font names are set in. */
+ (DKFont *)nameFont;

/* Drawn on @a surface: what is in @a rect, as @a state says (its
   selection, its paper).  A selected attribute's row is tinted; a
   selected relationship's line, and its role names, in the selection's
   colour. */
- (void)drawInRect:(NSRect)rect surface:(id<DKSurface>)surface state:(DKDrawingState *)state;

@end

NS_ASSUME_NONNULL_END
