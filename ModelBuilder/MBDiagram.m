/* ModelBuilder — a model version's UML class diagram (see MBDiagram.h).
   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license. */
#import "MBDiagram.h"
#import "CDModelCompiler.h"

/* A box's measures (diagram points) */
static const double MBBoxPadding = 10;
static const double MBBoxHeader = 26;
static const double MBBoxSubheader = 12;     /* {abstract} */
static const double MBBoxRow = 16;
static const double MBBoxMinWidth = 120;
static const double MBBoxMaxWidth = 340;
static const NSUInteger MBBoxMaxRows = 40;   /* more: "+ N more" */
static const double MBMargin = 40;
static const double MBLinkReach = 5;         /* how near a line a click picks it */
static const double MBLabelGap = 4;          /* between an end's mark and its labels */
/* How much longer a route may be to leave by a side no other line has */
static const double MBSpreadAllowance = 80;

@interface MBDiagramEntity ()
@property (nonatomic, readwrite) NSEntityDescription *entity;
@property (nonatomic, readwrite, copy) NSString *name;
@property (nonatomic, readwrite) MBSelection *item;
@property (nonatomic, readwrite, copy) NSArray<NSAttributeDescription *> *attributes;
@end

@implementation MBDiagramEntity
@end

@interface MBDiagramLink ()
@property (nonatomic, readwrite) MBDiagramLinkKind kind;
@property (nonatomic, readwrite, copy) NSString *from;
@property (nonatomic, readwrite, copy) NSString *to;
@property (nonatomic, readwrite, nullable) NSRelationshipDescription *relationship;
@property (nonatomic, readwrite, nullable) NSRelationshipDescription *inverse;
@property (nonatomic, readwrite) DKEdgeEnd fromEnd;
@property (nonatomic, readwrite) DKEdgeEnd toEnd;
@property (nonatomic, readwrite, copy, nullable) NSString *toRole;
@property (nonatomic, readwrite, copy, nullable) NSString *toMultiplicity;
@property (nonatomic, readwrite, copy, nullable) NSString *fromRole;
@property (nonatomic, readwrite, copy, nullable) NSString *fromMultiplicity;
/* Where its labels are set: [role, multiplicity] at each end */
@property (nonatomic) NSRect toRoleRect, toMultiplicityRect, fromRoleRect, fromMultiplicityRect;
@end

@implementation MBDiagramLink
@end

NSString *MBMultiplicityOfRelationship(NSRelationshipDescription *relationship)
{
  NSString *text;
  if (!relationship.isToMany) {
    text = relationship.isOptional ? @"0..1" : @"1";
  } else {
    /* A required to-many has at least one; an optional one may be empty. */
    NSUInteger low = relationship.isOptional ? 0 : MAX(relationship.minCount, (NSUInteger)1);
    NSUInteger high = relationship.maxCount;
    if (high == 0) text = low == 0 ? @"*" : [NSString stringWithFormat:@"%lu..*", (unsigned long)low];
    else if (low == high) text = [NSString stringWithFormat:@"%lu", (unsigned long)low];
    else text = [NSString stringWithFormat:@"%lu..%lu", (unsigned long)low, (unsigned long)high];
  }
  return relationship.isOrdered ? [text stringByAppendingString:@" {ordered}"] : text;
}

NSString *MBDiagramTextOfAttribute(NSAttributeDescription *attribute)
{
  /* A composite's attribute: the composite's name (momc's metadata). */
  NSString *type = [CDModelCompiler compositeNameOfAttribute:attribute];
  if (!type.length && attribute.attributeType == NSTransformableAttributeType &&
      attribute.attributeValueClassName.length)
    type = attribute.attributeValueClassName;
  if (!type.length) type = [CDModelCompiler nameForAttributeType:attribute.attributeType] ?: @"Undefined";
  Class derived = NSClassFromString(@"NSDerivedAttributeDescription");
  BOOL isDerived = derived && [attribute isKindOfClass:derived];
  return [NSString stringWithFormat:@"%@%@ : %@%@", isDerived ? @"/" : @"", attribute.name, type,
                                    attribute.isOptional ? @" [0..1]" : @""];
}

static MBSelection *MBItemOfRelationship(NSRelationshipDescription *relationship)
{
  return [MBSelection selectionOfKind:MBSelectionRelationship entityName:relationship.entity.name
                                 name:relationship.name configurationName:nil];
}

static MBSelection *MBItemOfAttribute(NSAttributeDescription *attribute, NSString *entityName)
{
  return [MBSelection selectionOfKind:MBSelectionAttribute entityName:entityName
                                 name:attribute.name configurationName:nil];
}

static NSValue *MBPoint(double x, double y)
{
  return [NSValue valueWithPoint:NSMakePoint(x, y)];
}

@implementation MBDiagram {
  NSMutableArray<MBDiagramEntity *> *_entities;
  NSMutableArray<MBDiagramLink *> *_links;
  NSMutableDictionary<NSString *, MBDiagramEntity *> *_byName;
  id<DKSurface> _measure;
  MBDiagram *_earlier;   /* while it is placed: whose lines may be kept */
}

- (instancetype)initWithModel:(NSManagedObjectModel *)model measure:(id<DKSurface>)surface
{
  return [self initWithModel:model measure:surface layouts:nil];
}

- (instancetype)initWithModel:(NSManagedObjectModel *)model
                      measure:(id<DKSurface>)surface
                      layouts:(NSDictionary<NSString *, NSDictionary *> *)layouts
{
  return [self initWithModel:model measure:surface layouts:layouts following:nil];
}

- (instancetype)initWithModel:(NSManagedObjectModel *)model
                      measure:(id<DKSurface>)surface
                      layouts:(NSDictionary<NSString *, NSDictionary *> *)layouts
                    following:(MBDiagram *)earlier
{
  self = [super init];
  if (!self) return nil;
  _measure = surface;
  _entities = [NSMutableArray array];
  _links = [NSMutableArray array];
  _byName = [NSMutableDictionary dictionary];
  NSArray *sorted = [model.entities sortedArrayUsingDescriptors:
      @[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]];
  for (NSEntityDescription *entity in sorted) {
    if (!entity.name.length) continue;
    MBDiagramEntity *box = [[MBDiagramEntity alloc] init];
    box.entity = entity;
    box.name = entity.name;
    box.item = [MBSelection entityNamed:entity.name];
    NSMutableArray *attributes = [NSMutableArray array];
    for (NSPropertyDescription *property in [CDModelCompiler declaredPropertiesOfEntity:entity])
      if ([property isKindOfClass:[NSAttributeDescription class]]) [attributes addObject:property];
    box.attributes = attributes;
    [_entities addObject:box];
    _byName[box.name] = box;
  }
  [self linkEntities];
  for (MBDiagramEntity *box in _entities)
    box.frame = (NSRect){ NSZeroPoint, [self sizeOf:box] };
  _earlier = earlier;
  [self applyLayouts:layouts ?: @{}];
  _earlier = nil;
  return self;
}

- (NSArray<MBDiagramEntity *> *)entities { return [_entities copy]; }
- (NSArray<MBDiagramLink *> *)links { return [_links copy]; }
- (MBDiagramEntity *)entityNamed:(NSString *)name { return name ? _byName[name] : nil; }

#pragma mark - Links: generalizations and associations

- (void)linkEntities
{
  NSMutableSet *drawn = [NSMutableSet set];   /* inverses already on a line */
  for (MBDiagramEntity *box in _entities) {
    NSEntityDescription *parent = box.entity.superentity;
    if (parent.name && _byName[parent.name]) {
      MBDiagramLink *link = [[MBDiagramLink alloc] init];
      link.kind = MBDiagramGeneralization;
      link.from = box.name;
      link.to = parent.name;
      link.fromEnd = DKEdgeEndNone;
      link.toEnd = DKEdgeEndTriangle;
      link.route = @[];
      [_links addObject:link];
    }
    for (NSPropertyDescription *property in [CDModelCompiler declaredPropertiesOfEntity:box.entity]) {
      if (![property isKindOfClass:[NSRelationshipDescription class]]) continue;
      NSRelationshipDescription *relationship = (NSRelationshipDescription *)property;
      if ([drawn containsObject:[NSValue valueWithNonretainedObject:relationship]]) continue;
      NSString *destination = relationship.destinationEntity.name;
      if (!destination || !_byName[destination]) continue;
      NSRelationshipDescription *inverse = relationship.inverseRelationship;
      if (inverse.inverseRelationship != relationship) inverse = nil;   /* not each other's */
      BOOL symmetric = inverse == relationship;                         /* its own inverse */
      if (symmetric) inverse = nil;
      if (inverse) [drawn addObject:[NSValue valueWithNonretainedObject:inverse]];

      MBDiagramLink *link = [[MBDiagramLink alloc] init];
      link.kind = MBDiagramAssociation;
      link.from = box.name;
      link.to = destination;
      link.relationship = relationship;
      link.inverse = inverse;
      /* A cascade makes its entity the whole: a composition's diamond there. */
      link.fromEnd = relationship.deleteRule == NSCascadeDeleteRule ? DKEdgeEndFilledDiamond : DKEdgeEndNone;
      if (inverse) link.toEnd = inverse.deleteRule == NSCascadeDeleteRule ? DKEdgeEndFilledDiamond : DKEdgeEndNone;
      else link.toEnd = symmetric ? DKEdgeEndNone : DKEdgeEndOpenArrow;
      link.toRole = relationship.name;
      link.toMultiplicity = MBMultiplicityOfRelationship(relationship);
      link.fromRole = inverse.name;
      link.fromMultiplicity = inverse ? MBMultiplicityOfRelationship(inverse) : nil;
      link.route = @[];
      [_links addObject:link];
    }
  }
}

#pragma mark - Measures, layout, routes

static DKFont *MBTitleFont(void) { return [DKFont systemFontOfSize:12 bold:YES]; }
static DKFont *MBTextFont(void) { return [DKFont systemFontOfSize:11 bold:NO]; }
static DKFont *MBSmallFont(void) { return [DKFont systemFontOfSize:10 bold:NO]; }

+ (DKFont *)nameFont { return MBTitleFont(); }

- (double)headerHeightOf:(MBDiagramEntity *)box
{
  return MBBoxHeader + (box.entity.isAbstract ? MBBoxSubheader : 0);
}

- (NSUInteger)rowsOf:(MBDiagramEntity *)box
{
  NSUInteger count = box.attributes.count;
  return count > MBBoxMaxRows ? MBBoxMaxRows + 1 : count;
}

- (NSSize)sizeOf:(MBDiagramEntity *)box
{
  double width = [_measure sizeOfText:box.name font:MBTitleFont()].width;
  for (NSAttributeDescription *attribute in box.attributes)
    width = MAX(width, [_measure sizeOfText:MBDiagramTextOfAttribute(attribute) font:MBTextFont()].width);
  width = MIN(MBBoxMaxWidth, MAX(MBBoxMinWidth, ceil(width + 2 * MBBoxPadding)));
  double height = [self headerHeightOf:box] + MAX([self rowsOf:box], (NSUInteger)1) * MBBoxRow + 6;
  return NSMakeSize(width, ceil(height));
}

- (void)arrange
{
  DKLayeredLayout *layout = [[DKLayeredLayout alloc] init];
  layout.direction = DKLayoutTopToBottom;
  layout.layerSpacing = 80;   /* room for the role names */
  layout.nodeSpacing = 60;
  for (MBDiagramEntity *box in _entities) [layout addNode:box.name size:box.frame.size];
  for (MBDiagramLink *link in _links) {
    if ([link.from isEqualToString:link.to]) continue;
    if (link.kind == MBDiagramGeneralization) {
      [layout addEdgeFrom:link.to to:link.from];   /* the parent above */
      continue;
    }
    /* The one of a one-to-many above its many. */
    NSRelationshipDescription *relationship = link.relationship, *inverse = link.inverse;
    if (!relationship.isToMany && inverse.isToMany) [layout addEdgeFrom:link.to to:link.from];
    else [layout addEdgeFrom:link.from to:link.to];
  }
  NSDictionary<NSString *, NSValue *> *frames = [layout layout];
  for (MBDiagramEntity *box in _entities) {
    NSValue *frame = frames[box.name];
    if (frame) box.frame = NSOffsetRect(frame.rectValue, MBMargin, MBMargin);
  }
  [self routeAll];
}

- (NSArray<NSValue *> *)obstaclesBut:(MBDiagramLink *)link
{
  NSMutableArray *obstacles = [NSMutableArray array];
  for (MBDiagramEntity *box in _entities) {
    if ([box.name isEqualToString:link.from] || [box.name isEqualToString:link.to]) continue;
    [obstacles addObject:[NSValue valueWithRect:box.frame]];
  }
  return obstacles;
}

/* The side of the rectangle a route's end is on. */
static DKRouteSides MBSideOf(NSPoint point, NSRect rect)
{
  double left = fabs(point.x - NSMinX(rect)), right = fabs(point.x - NSMaxX(rect));
  double top = fabs(point.y - NSMinY(rect)), bottom = fabs(point.y - NSMaxY(rect));
  double least = MIN(MIN(left, right), MIN(top, bottom));
  if (least == left) return DKRouteSideLeft;
  if (least == right) return DKRouteSideRight;
  if (least == top) return DKRouteSideTop;
  return DKRouteSideBottom;
}

/* The sides of a box the other lines already meet it by (a loop by two). */
- (DKRouteSides)sidesUsedAt:(NSString *)name but:(MBDiagramLink *)link
{
  NSRect frame = _byName[name].frame;
  DKRouteSides sides = 0;
  for (MBDiagramLink *other in _links) {
    if (other == link || other.route.count < 2) continue;
    if ([other.from isEqualToString:name]) sides |= MBSideOf(other.route.firstObject.pointValue, frame);
    if ([other.to isEqualToString:name]) sides |= MBSideOf(other.route.lastObject.pointValue, frame);
  }
  return sides;
}

static BOOL MBIsLoop(MBDiagramLink *link)
{
  return [link.from isEqualToString:link.to];
}

static NSUInteger MBSideCount(DKRouteSides sides)
{
  NSUInteger count = 0;
  for (; sides; sides &= sides - 1) count++;
  return count;
}

/* An entity's relationship to itself: a loop round a corner of its box,
   out of a side and back over its top or under its bottom, or out of a
   side and back into it -- whichever meets the sides the other lines leave
   free (top right first); each further loop outside the one before. */
- (NSArray<NSValue *> *)loopOf:(MBDiagramLink *)link
{
  NSUInteger index = 0;
  DKRouteSides used = 0;
  NSRect frame = _byName[link.from].frame;
  for (MBDiagramLink *other in _links) {
    if (other == link) continue;
    if (MBIsLoop(other)) {
      if ([other.from isEqualToString:link.from] && [_links indexOfObjectIdenticalTo:other] < [_links indexOfObjectIdenticalTo:link])
        index++;
      continue;
    }
    if (other.route.count < 2) continue;
    if ([other.from isEqualToString:link.from]) used |= MBSideOf([other.route.firstObject pointValue], frame);
    if ([other.to isEqualToString:link.from]) used |= MBSideOf([other.route.lastObject pointValue], frame);
  }
  const DKRouteSides shapes[] = { DKRouteSideRight | DKRouteSideTop, DKRouteSideRight | DKRouteSideBottom,
                                  DKRouteSideLeft | DKRouteSideTop, DKRouteSideLeft | DKRouteSideBottom,
                                  DKRouteSideRight, DKRouteSideLeft };
  DKRouteSides shape = shapes[0];
  for (NSUInteger i = 1; i < 6; i++)
    if (MBSideCount(shapes[i] & used) < MBSideCount(shape & used)) shape = shapes[i];
  double sx = (shape & DKRouteSideRight) ? 1 : -1;
  double side = sx > 0 ? NSMaxX(frame) : NSMinX(frame), step = 18 * index;
  double outX = side + sx * (28 + step);
  if (!(shape & DKRouteSidesVertical)) {
    /* Out of the side and back into it, inside the one before. */
    double inset = MIN(10 + 6 * index, NSHeight(frame) / 2 - 4);
    double y1 = NSMinY(frame) + inset, y2 = NSMaxY(frame) - inset;
    return @[ MBPoint(side, y1), MBPoint(outX, y1), MBPoint(outX, y2), MBPoint(side, y2) ];
  }
  double sy = (shape & DKRouteSideTop) ? -1 : 1;
  double edge = sy < 0 ? NSMinY(frame) : NSMaxY(frame);
  double y = edge - sy * (14 + 10 * index);
  double outY = edge + sy * (24 + step), backX = side - sx * (34 + step);
  return @[ MBPoint(side, y), MBPoint(outX, y), MBPoint(outX, outY), MBPoint(backX, outY), MBPoint(backX, edge) ];
}

- (void)route:(MBDiagramLink *)link
{
  if ([link.from isEqualToString:link.to]) {
    link.route = [self loopOf:link];
    [self placeLabelsOf:link];
    return;
  }
  NSRect from = _byName[link.from].frame, to = _byName[link.to].frame;
  NSArray *obstacles = [self obstaclesBut:link];
  NSArray *route = [DKOrthogonalRouter routeFrom:from to:to avoiding:obstacles];
  /* A generalization up from its child's top into its parent's bottom, as
     UML draws a hierarchy, unless that goes through more boxes. */
  if (link.kind == MBDiagramGeneralization && route.count >= 2 && NSMinY(from) > NSMaxY(to)) {
    NSArray *upright = [DKOrthogonalRouter routeFrom:from sides:DKRouteSideTop to:to sides:DKRouteSideBottom
                                            avoiding:obstacles];
    if (upright.count >= 2 && [DKOrthogonalRouter crossingsOfRoute:upright obstacles:obstacles] <=
                                  [DKOrthogonalRouter crossingsOfRoute:route obstacles:obstacles])
      route = upright;
  }
  /* An association leaves by a side no other line meets its boxes by, when
     that is not much longer, so that the ends' names do not pile up; a
     generalization's lines meet at their parent, as UML draws them. */
  if (link.kind == MBDiagramAssociation && route.count >= 2) {
    DKRouteSides usedFrom = [self sidesUsedAt:link.from but:link], usedTo = [self sidesUsedAt:link.to but:link];
    BOOL crowded = (MBSideOf([route.firstObject pointValue], from) & usedFrom) ||
                   (MBSideOf([route.lastObject pointValue], to) & usedTo);
    DKRouteSides freeFrom = DKRouteSidesAny & ~usedFrom, freeTo = DKRouteSidesAny & ~usedTo;
    if (crowded && (freeFrom || freeTo)) {
      NSArray *spread = [DKOrthogonalRouter routeFrom:from sides:freeFrom ?: DKRouteSidesAny
                                                   to:to sides:freeTo ?: DKRouteSidesAny avoiding:obstacles];
      if (spread.count >= 2 &&
          [DKOrthogonalRouter crossingsOfRoute:spread obstacles:obstacles] <=
              [DKOrthogonalRouter crossingsOfRoute:route obstacles:obstacles] &&
          DKRouteLength(spread) <= DKRouteLength(route) + MBSpreadAllowance)
        route = spread;
    }
  }
  link.route = route;
  [self placeLabelsOf:link];
}

/* What a line is, across diagrams of one model: its kind, its boxes and
   its relationships. */
static NSString *MBKeyOf(MBDiagramLink *link)
{
  return [NSString stringWithFormat:@"%ld %@ %@ %@ %@", (long)link.kind, link.from, link.to,
                                    link.relationship.name ?: @"", link.inverse.name ?: @""];
}

/* The earlier diagram's routes that still do: both boxes where they were,
   and through no box now. */
- (NSDictionary<NSString *, NSArray *> *)routesKeptFrom:(MBDiagram *)earlier
{
  if (!earlier) return @{};
  NSMutableDictionary *kept = [NSMutableDictionary dictionary];
  for (MBDiagramLink *old in earlier->_links) {
    if (MBIsLoop(old) || old.route.count < 2) continue;
    MBDiagramEntity *from = _byName[old.from], *to = _byName[old.to];
    MBDiagramEntity *oldFrom = earlier->_byName[old.from], *oldTo = earlier->_byName[old.to];
    if (!from || !to || !NSEqualRects(from.frame, oldFrom.frame) || !NSEqualRects(to.frame, oldTo.frame)) continue;
    kept[MBKeyOf(old)] = old.route;
  }
  return kept;
}

- (void)routeAll
{
  NSDictionary *kept = [self routesKeptFrom:_earlier];
  for (MBDiagramLink *link in _links) link.route = @[];
  for (MBDiagramLink *link in _links) {
    NSArray *route = kept[MBKeyOf(link)];
    if (route && [DKOrthogonalRouter crossingsOfRoute:route obstacles:[self obstaclesBut:link]] == 0) {
      link.route = route;
      [self placeLabelsOf:link];   /* its names may be new */
    }
  }
  /* Generalizations first: the associations keep off their sides; the
     loops last, round the corners the rest leave free. */
  for (MBDiagramLink *link in _links)
    if (link.kind == MBDiagramGeneralization && link.route.count < 2) [self route:link];
  for (MBDiagramLink *link in _links)
    if (link.kind == MBDiagramAssociation && !MBIsLoop(link) && link.route.count < 2) [self route:link];
  for (MBDiagramLink *link in _links)
    if (MBIsLoop(link)) [self route:link];
}

/* An end's role name and multiplicity, beside the line where it meets the
   box, short of the end's mark: across a line that comes in level, the
   name over it and the multiplicity under; beside one that comes in
   upright, the name left of it and the multiplicity right -- each the
   other way round when the line turns, nearer than the name is long, to
   the name's side (@a beyond: the route's point before @a previous). */
- (void)labelEndAt:(NSPoint)tip from:(NSPoint)previous beyond:(NSValue *)beyond end:(DKEdgeEnd)end
              role:(NSString *)role multiplicity:(NSString *)multiplicity
          roleRect:(NSRect *)roleRect multiplicityRect:(NSRect *)multiplicityRect
{
  NSSize roleSize = role.length ? [_measure sizeOfText:role font:MBSmallFont()] : NSZeroSize;
  NSSize countSize = multiplicity.length ? [_measure sizeOfText:multiplicity font:MBSmallFont()] : NSZeroSize;
  double back = (end == DKEdgeEndNone ? 0 : DKEdgeEndLength(end, 1)) + MBLabelGap;
  double dx = tip.x - previous.x, dy = tip.y - previous.y;
  NSPoint bend = beyond ? beyond.pointValue : previous;
  if (fabs(dx) >= fabs(dy)) {
    BOOL rightward = dx >= 0;   /* the box is to the right of the tip */
    BOOL swap = fabs(dx) < back + roleSize.width + 2 && bend.y < previous.y;   /* it turns up, soon */
    double roleX = rightward ? tip.x - back - roleSize.width : tip.x + back;
    double countX = rightward ? tip.x - back - countSize.width : tip.x + back;
    double above = tip.y - 2, below = tip.y + 2;
    *roleRect = NSMakeRect(roleX, swap ? below : above - roleSize.height, roleSize.width, roleSize.height);
    *multiplicityRect = NSMakeRect(countX, swap ? above - countSize.height : below, countSize.width, countSize.height);
  } else {
    BOOL downward = dy >= 0;    /* the box is below the tip */
    BOOL swap = fabs(dy) < back + roleSize.height + 2 && bend.x < previous.x;  /* it turns left, soon */
    double roleY = downward ? tip.y - back - roleSize.height : tip.y + back;
    double countY = downward ? tip.y - back - countSize.height : tip.y + back;
    double left = tip.x - 4, right = tip.x + 4;
    *roleRect = NSMakeRect(swap ? right : left - roleSize.width, roleY, roleSize.width, roleSize.height);
    *multiplicityRect = NSMakeRect(swap ? left - countSize.width : right, countY, countSize.width, countSize.height);
  }
  if (!role.length) *roleRect = NSZeroRect;
  if (!multiplicity.length) *multiplicityRect = NSZeroRect;
}

- (void)placeLabelsOf:(MBDiagramLink *)link
{
  link.toRoleRect = link.toMultiplicityRect = link.fromRoleRect = link.fromMultiplicityRect = NSZeroRect;
  NSArray *route = link.route;
  if (link.kind != MBDiagramAssociation || route.count < 2) return;
  NSRect role, count;
  NSUInteger n = route.count;
  [self labelEndAt:[route[n - 1] pointValue] from:[route[n - 2] pointValue] beyond:n > 2 ? route[n - 3] : nil
               end:link.toEnd role:link.toRole multiplicity:link.toMultiplicity
          roleRect:&role multiplicityRect:&count];
  link.toRoleRect = role;
  link.toMultiplicityRect = count;
  [self labelEndAt:[route[0] pointValue] from:[route[1] pointValue] beyond:n > 2 ? route[2] : nil
               end:link.fromEnd role:link.fromRole multiplicity:link.fromMultiplicity
          roleRect:&role multiplicityRect:&count];
  link.fromRoleRect = role;
  link.fromMultiplicityRect = count;
}

- (void)moveEntities:(NSArray<NSString *> *)names by:(NSSize)delta
{
  NSSet *moved = [NSSet setWithArray:names];
  for (NSString *name in names) {
    MBDiagramEntity *box = _byName[name];
    box.frame = NSOffsetRect(box.frame, delta.width, delta.height);
  }
  for (MBDiagramLink *link in _links) {
    BOOL fromMoved = [moved containsObject:link.from], toMoved = [moved containsObject:link.to];
    if ((!fromMoved && !toMoved) || MBIsLoop(link)) continue;
    /* Both ends moved: the route with them; one: its bends kept, if they can be. */
    if (fromMoved && toMoved) {
      NSMutableArray *route = [NSMutableArray array];
      for (NSValue *point in link.route)
        [route addObject:MBPoint(point.pointValue.x + delta.width, point.pointValue.y + delta.height)];
      link.route = route;
      [self placeLabelsOf:link];
      continue;
    }
    NSArray *kept = link.route.count >= 2
        ? [DKOrthogonalRouter keptRoute:link.route source:_byName[link.from].frame target:_byName[link.to].frame
                            sourceMoved:fromMoved ? delta : NSZeroSize targetMoved:toMoved ? delta : NSZeroSize]
        : nil;
    if (kept) {
      link.route = kept;
      [self placeLabelsOf:link];
    } else {
      [self route:link];
    }
  }
  /* The moved boxes' loops last, round the corners their lines leave free. */
  for (MBDiagramLink *link in _links)
    if (MBIsLoop(link) && [moved containsObject:link.from]) [self route:link];
}

static NSRect MBUnion(NSRect a, NSRect b)
{
  if (NSIsEmptyRect(b)) return a;
  return NSIsEmptyRect(a) ? b : NSUnionRect(a, b);
}

- (NSRect)bounds
{
  NSRect bounds = NSZeroRect;
  for (MBDiagramEntity *box in _entities) bounds = MBUnion(bounds, box.frame);
  for (MBDiagramLink *link in _links) {
    for (NSValue *point in link.route)
      bounds = MBUnion(bounds, NSMakeRect(point.pointValue.x - 1, point.pointValue.y - 1, 2, 2));
    bounds = MBUnion(bounds, link.toRoleRect);
    bounds = MBUnion(bounds, link.toMultiplicityRect);
    bounds = MBUnion(bounds, link.fromRoleRect);
    bounds = MBUnion(bounds, link.fromMultiplicityRect);
  }
  return NSIsEmptyRect(bounds) ? NSMakeRect(0, 0, 400, 300) : NSInsetRect(bounds, -MBMargin, -MBMargin);
}

#pragma mark - Where the boxes are kept

static NSString *MBWhole(double value)
{
  return [NSString stringWithFormat:@"%.0f", round(value)];
}

- (NSDictionary<NSString *, NSDictionary *> *)layouts
{
  NSMutableDictionary *layouts = [NSMutableDictionary dictionary];
  for (MBDiagramEntity *box in _entities) {
    NSRect frame = box.frame;
    layouts[box.name] = @{ @"positionX" : MBWhole(NSMinX(frame)), @"positionY" : MBWhole(NSMinY(frame)),
                           @"width" : MBWhole(NSWidth(frame)), @"height" : MBWhole(NSHeight(frame)) };
  }
  return layouts;
}

+ (NSDictionary *)layoutOfNewBoxAt:(NSPoint)point
{
  /* An empty box's size, near enough: the diagram measures it when it is
     made again, and keeps the place. */
  return @{ @"positionX" : MBWhole(point.x - 60), @"positionY" : MBWhole(point.y - 16),
            @"width" : @"120", @"height" : @"48" };
}

- (NSArray<NSString *> *)applyLayouts:(NSDictionary<NSString *, NSDictionary *> *)layouts
{
  NSMutableArray<MBDiagramEntity *> *placed = [NSMutableArray array], *unplaced = [NSMutableArray array];
  NSMutableSet *origins = [NSMutableSet set];
  for (MBDiagramEntity *box in _entities) {
    NSDictionary *layout = layouts[box.name];
    NSString *x = [layout[@"positionX"] description], *y = [layout[@"positionY"] description];
    NSString *origin = [NSString stringWithFormat:@"%@ %@", x, y];
    if (!x.length || !y.length || [origins containsObject:origin]) {
      [unplaced addObject:box];
      continue;
    }
    [origins addObject:origin];
    box.frame = (NSRect){ NSMakePoint(x.doubleValue, y.doubleValue), box.frame.size };
    [placed addObject:box];
  }
  _laidOut = [unplaced valueForKey:@"name"];
  if (unplaced.count == 0) {
    [self routeAll];
    return _laidOut;
  }
  if (placed.count == 0) {
    [self arrange];
    return _laidOut;
  }
  /* Each box laid out beside one it is linked to, else right of them all. */
  NSMutableArray *occupied = [NSMutableArray array];
  NSRect extent = NSZeroRect;
  for (MBDiagramEntity *box in placed) {
    [occupied addObject:[NSValue valueWithRect:box.frame]];
    extent = MBUnion(extent, box.frame);
  }
  for (MBDiagramEntity *box in unplaced) {
    NSSize size = box.frame.size;
    MBDiagramEntity *neighbour = nil;
    for (MBDiagramLink *link in _links) {
      NSString *other = [link.from isEqualToString:box.name] ? link.to
                      : [link.to isEqualToString:box.name] ? link.from : nil;
      if (other && [placed containsObject:_byName[other]] && _byName[other] != box) {
        neighbour = _byName[other];
        break;
      }
    }
    NSPoint near = neighbour
        ? NSMakePoint(NSMaxX(neighbour.frame) + 80 + size.width / 2, NSMidY(neighbour.frame))
        : NSMakePoint(NSMaxX(extent) + 80 + size.width / 2, NSMinY(extent) + size.height / 2);
    box.frame = DKFreeSpotNear(size, near, occupied, 40);
    [occupied addObject:[NSValue valueWithRect:box.frame]];
    extent = MBUnion(extent, box.frame);
    [placed addObject:box];
  }
  [self routeAll];
  return _laidOut;
}

#pragma mark - What is where

- (NSRect)rowOf:(NSUInteger)index in:(MBDiagramEntity *)box
{
  NSRect frame = box.frame;
  return NSMakeRect(NSMinX(frame) + 1, NSMinY(frame) + [self headerHeightOf:box] + 3 + index * MBBoxRow,
                    NSWidth(frame) - 2, MBBoxRow);
}

- (NSRect)nameRectOfEntityNamed:(NSString *)name
{
  MBDiagramEntity *box = _byName[name];
  if (!box) return NSZeroRect;
  NSRect frame = box.frame;
  return NSMakeRect(NSMinX(frame) + 4, NSMinY(frame) + 4, NSWidth(frame) - 8, 18);
}

- (MBSelection *)itemAtPoint:(NSPoint)point
{
  for (MBDiagramEntity *box in [_entities reverseObjectEnumerator]) {
    if (!NSPointInRect(point, box.frame)) continue;
    NSUInteger shown = MIN(box.attributes.count, MBBoxMaxRows);
    for (NSUInteger i = 0; i < shown; i++)
      if (NSPointInRect(point, [self rowOf:i in:box])) return MBItemOfAttribute(box.attributes[i], box.name);
    return box.item;
  }
  for (MBDiagramLink *link in _links) {
    if (link.kind != MBDiagramAssociation) continue;
    if (NSPointInRect(point, link.toRoleRect) || NSPointInRect(point, link.toMultiplicityRect))
      return MBItemOfRelationship(link.relationship);
    if (link.inverse && (NSPointInRect(point, link.fromRoleRect) || NSPointInRect(point, link.fromMultiplicityRect)))
      return MBItemOfRelationship(link.inverse);
  }
  MBDiagramLink *nearest = nil;
  double distance = MBLinkReach;
  for (MBDiagramLink *link in _links) {
    if (link.kind != MBDiagramAssociation) continue;
    double d = DKDistanceToRoute(point, link.route);
    if (d <= distance) {
      nearest = link;
      distance = d;
    }
  }
  if (!nearest) return nil;
  /* Of an inverse pair, the relationship whose end is nearer: a
     relationship's end is at its destination. */
  NSPoint first = [nearest.route.firstObject pointValue], last = [nearest.route.lastObject pointValue];
  double toFirst = hypot(point.x - first.x, point.y - first.y), toLast = hypot(point.x - last.x, point.y - last.y);
  return MBItemOfRelationship(nearest.inverse && toFirst < toLast ? nearest.inverse : nearest.relationship);
}

- (NSArray<MBSelection *> *)entitiesInRect:(NSRect)rect
{
  NSMutableArray *found = [NSMutableArray array];
  for (MBDiagramEntity *box in _entities)
    if (NSIntersectsRect(rect, box.frame)) [found addObject:box.item];
  return found;
}

- (MBDiagramEntity *)entityOfItem:(MBSelection *)item
{
  if (item.kind != MBSelectionEntity && item.kind != MBSelectionAttribute) return nil;
  return item.entityName ? _byName[item.entityName] : nil;
}

static BOOL MBIsRelationship(NSRelationshipDescription *relationship, MBSelection *item)
{
  return relationship && [relationship.name isEqualToString:item.name] &&
         [relationship.entity.name isEqualToString:item.entityName];
}

- (MBDiagramLink *)linkOfRelationshipItem:(MBSelection *)item
{
  if (item.kind != MBSelectionRelationship) return nil;
  for (MBDiagramLink *link in _links)
    if (MBIsRelationship(link.relationship, item) || MBIsRelationship(link.inverse, item)) return link;
  return nil;
}

- (NSRect)frameOfItem:(MBSelection *)item
{
  MBDiagramLink *link = [self linkOfRelationshipItem:item];
  if (link) {
    NSRect frame = DKRouteBounds(link.route);
    frame = MBUnion(frame, link.toRoleRect);
    return MBUnion(frame, link.fromRoleRect);
  }
  MBDiagramEntity *box = [self entityOfItem:item];
  if (!box) return NSZeroRect;
  if (item.kind == MBSelectionEntity) return box.frame;
  NSUInteger index = [[box.attributes valueForKey:@"name"] indexOfObject:item.name];
  return index < MBBoxMaxRows ? [self rowOf:index in:box] : box.frame;
}

#pragma mark - Drawing

typedef struct {
  DKColor paper, box, header, text, faint, line, rule, selection;
} MBColors;

static MBColors MBColorsOf(DKDrawingState *state)
{
  if (state.dark) {
    return (MBColors){ DKColorMake(0.12, 0.12, 0.13, 1), DKColorMake(0.17, 0.17, 0.19, 1),
                       DKColorMake(0.24, 0.27, 0.34, 1), DKColorMake(0.92, 0.92, 0.94, 1),
                       DKColorMake(0.6, 0.6, 0.65, 1), DKColorMake(0.62, 0.66, 0.75, 1),
                       DKColorMake(0.36, 0.36, 0.4, 1), DKColorMake(0.35, 0.6, 1, 1) };
  }
  return (MBColors){ DKColorMake(1, 1, 1, 1), DKColorMake(1, 1, 1, 1),
                     DKColorMake(0.93, 0.94, 0.97, 1), DKColorMake(0.1, 0.1, 0.12, 1),
                     DKColorMake(0.45, 0.45, 0.5, 1), DKColorMake(0.3, 0.33, 0.4, 1),
                     DKColorMake(0.6, 0.62, 0.68, 1), DKColorMake(0.1, 0.45, 0.95, 1) };
}

- (BOOL)isSelectedLink:(MBDiagramLink *)link state:(DKDrawingState *)state
{
  if (link.kind != MBDiagramAssociation) return NO;
  return [state showsSelected:MBItemOfRelationship(link.relationship)] ||
         (link.inverse && [state showsSelected:MBItemOfRelationship(link.inverse)]);
}

- (void)drawLabelsOf:(MBDiagramLink *)link surface:(id<DKSurface>)surface color:(DKColor)color
{
  if (link.toRole.length)
    [surface drawText:link.toRole at:link.toRoleRect.origin font:MBSmallFont() color:color centered:NO];
  if (link.toMultiplicity.length)
    [surface drawText:link.toMultiplicity at:link.toMultiplicityRect.origin font:MBSmallFont() color:color centered:NO];
  if (link.fromRole.length)
    [surface drawText:link.fromRole at:link.fromRoleRect.origin font:MBSmallFont() color:color centered:NO];
  if (link.fromMultiplicity.length)
    [surface drawText:link.fromMultiplicity at:link.fromMultiplicityRect.origin font:MBSmallFont() color:color centered:NO];
}

- (void)drawBox:(MBDiagramEntity *)box surface:(id<DKSurface>)surface colors:(MBColors)colors state:(DKDrawingState *)state
{
  BOOL selected = [state showsSelected:box.item];
  NSRect frame = box.frame;
  double header = [self headerHeightOf:box];
  DKPath *outline = [DKPath pathWithRoundedRect:frame radius:3];
  [surface fillPath:outline color:colors.box];
  /* The name compartment: the name, and {abstract} under it */
  NSRect band = NSMakeRect(NSMinX(frame), NSMinY(frame), NSWidth(frame), header);
  [surface fillPath:[DKPath pathWithRoundedRect:band radius:3] color:colors.header];
  [surface fillPath:[DKPath pathWithRect:NSMakeRect(NSMinX(band), NSMaxY(band) - 3, NSWidth(band), 3)]
              color:colors.header];
  [surface drawText:box.name at:NSMakePoint(NSMidX(frame), NSMinY(frame) + 6) font:MBTitleFont()
              color:colors.text centered:YES];
  if (box.entity.isAbstract)
    [surface drawText:@"{abstract}" at:NSMakePoint(NSMidX(frame), NSMinY(frame) + MBBoxHeader - 4)
                 font:MBSmallFont() color:colors.faint centered:YES];
  [surface strokePath:[DKPath pathWithLineFrom:NSMakePoint(NSMinX(frame), NSMinY(frame) + header)
                                            to:NSMakePoint(NSMaxX(frame), NSMinY(frame) + header)]
                color:colors.rule width:1 style:DKStrokeSolid];
  /* The attributes compartment */
  NSUInteger shown = MIN(box.attributes.count, MBBoxMaxRows);
  for (NSUInteger i = 0; i < shown; i++) {
    NSAttributeDescription *attribute = box.attributes[i];
    NSRect row = [self rowOf:i in:box];
    if ([state showsSelected:MBItemOfAttribute(attribute, box.name)])
      [surface fillPath:[DKPath pathWithRect:row] color:DKColorWithAlpha(colors.selection, 0.25)];
    [surface drawText:MBDiagramTextOfAttribute(attribute)
               inRect:NSMakeRect(NSMinX(frame) + MBBoxPadding, NSMinY(row) + 1, NSWidth(frame) - 2 * MBBoxPadding, 15)
                 font:MBTextFont() color:colors.text];
  }
  if (box.attributes.count > shown) {
    NSRect row = [self rowOf:shown in:box];
    [surface drawText:[NSString stringWithFormat:@"+ %lu more", (unsigned long)(box.attributes.count - shown)]
               inRect:NSMakeRect(NSMinX(frame) + MBBoxPadding, NSMinY(row) + 1, NSWidth(frame) - 2 * MBBoxPadding, 15)
                 font:MBSmallFont() color:colors.faint];
  }
  [surface strokePath:outline color:selected ? colors.selection : colors.rule
                width:selected ? 2.5 : 1 style:DKStrokeSolid];
}

- (void)drawInRect:(NSRect)rect surface:(id<DKSurface>)surface state:(DKDrawingState *)state
{
  MBColors colors = MBColorsOf(state);
  [surface fillPath:[DKPath pathWithRect:rect] color:colors.paper];
  /* The lines and their ends' names, a selected one over the rest */
  NSMutableArray *selectedLinks = [NSMutableArray array];
  for (MBDiagramLink *link in _links) {
    if (link.route.count < 2) continue;
    if ([self isSelectedLink:link state:state]) {
      [selectedLinks addObject:link];
      continue;
    }
    DKDrawRoute(surface, link.route, colors.line, 1.2, DKStrokeSolid, link.fromEnd, link.toEnd);
    [self drawLabelsOf:link surface:surface color:colors.faint];
  }
  for (MBDiagramLink *link in selectedLinks) {
    DKDrawRoute(surface, link.route, colors.selection, 2.2, DKStrokeSolid, link.fromEnd, link.toEnd);
    [self drawLabelsOf:link surface:surface color:colors.selection];
  }
  for (MBDiagramEntity *box in _entities) {
    if (!NSIntersectsRect(NSInsetRect(box.frame, -4, -4), rect)) continue;
    [self drawBox:box surface:surface colors:colors state:state];
  }
}

@end
