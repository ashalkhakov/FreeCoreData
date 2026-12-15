/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */

/* The structure of this store deliberately follows
   CoreData/NSSQLitePersistentStore.m: same schema, same naming, same
   decisions about what is pushed into SQL and what is evaluated in memory.
   Where the two differ, PostgreSQL's way is commented.

   This file uses the framework's PUBLIC headers only (see ../README.md), so
   it also compiles against Apple's CoreData on macOS. */

#import "CDSQLStore.h"
#import "CDSQLQuery.h"
#import <objc/runtime.h>
#include <math.h>
#include <float.h>

static long long advisoryLockKeyForSchema(NSString *schema);

NSString * const CDSQLStoreSchemaNameOption=@"CDSQLStoreSchemaName";
NSString * const CDSQLStoreMigrateSchemaOption=@"CDSQLStoreMigrateSchema";


/* The value of Z_VERSION written by (and accepted from) this store. */
enum { CDSQLStoreMetadataVersion=1 };

/* An IN list of primary keys is written out as literals rather than bound
   parameters, so its size is bounded by the statement the server will
   accept rather than by any parameter limit.  A hundred thousand keys is
   about a megabyte of SQL, which both servers take; past that the predicate
   is evaluated in memory, which is slower and always right. */
enum { CDSQLStoreMaxInListLiterals=100000 };

/* ------------------------------------------------------------------ */
#pragma mark - Distances
/* ------------------------------------------------------------------ */

/* The distance of a point from another (the framework's CDDistance.h, which
   these stores do not link: Apple's Core Data has none of it):

       FUNCTION(location, 'cd_distanceToLatitude:longitude:', 46.52, 6.63)

   metres by the haversine formula on a sphere of radius 6 371 008.8 m,
   written out in SQL with the functions PostgreSQL, MySQL and MariaDB all
   have.  The server's sine may differ from this process's in the last
   bit, so a row right at a limit may fall either side of it. */
static NSString * const CDSQLDistanceFunctionName=@"cd_distanceToLatitude:longitude:";
static const double     CDSQLEarthRadius=6371008.8;

static BOOL isDistanceExpression(NSExpression *expression){
   return [expression expressionType]==NSFunctionExpressionType && [[expression function] isEqualToString:CDSQLDistanceFunctionName];
}

/* A number as SQL writes it, exactly; nil for one SQL has no literal for. */
static NSString *sqlDoubleLiteral(double value){
   if(!isfinite(value))
    return nil;
   return [NSString stringWithFormat:@"%.17g",value];
}

static NSString *distanceSQL(NSString *latitudeColumn,NSString *longitudeColumn,double latitude,double longitude){
   NSString *pointLatitude=sqlDoubleLiteral(latitude),*pointLongitude=sqlDoubleLiteral(longitude);

   /* NULL without a point: PostgreSQL's LEAST would pass over a NULL. */
   return [NSString stringWithFormat:@"(CASE WHEN %@ IS NULL OR %@ IS NULL THEN NULL"
                                     @" ELSE 2 * %@ * ASIN(SQRT(LEAST(1, POWER(SIN((RADIANS(%@) - RADIANS(%@)) / 2), 2)"
                                     @" + COS(RADIANS(%@)) * COS(RADIANS(%@)) * POWER(SIN((RADIANS(%@) - RADIANS(%@)) / 2), 2)))) END)",
                                     latitudeColumn,longitudeColumn,
                                     sqlDoubleLiteral(CDSQLEarthRadius),latitudeColumn,pointLatitude,
                                     pointLatitude,latitudeColumn,longitudeColumn,pointLongitude];
}

/* The bounds of the circle of radius metres around a point: the latitudes
   of its rows, into bounds[0..1], and their longitudes, into bounds[2..3],
   where there are any.  Slightly larger than the circle, so that rounding
   never leaves a row out; without longitudes (NO) where the circle reaches
   a pole or the 180th meridian.  Nothing (-1) where it covers the Earth. */
static int distanceBounds(double latitude,double longitude,double radius,double *bounds){
   double angle=radius/CDSQLEarthRadius;

   if(!isfinite(angle) || angle<0 || angle>=M_PI/2 || !isfinite(latitude) || !isfinite(longitude))
    return -1;

   double degrees=180.0/M_PI;
   double margin=1e-9;
   double latitudeSpan=angle*degrees*(1+margin)+margin;

   bounds[0]=latitude-latitudeSpan;
   bounds[1]=latitude+latitudeSpan;
   if(bounds[0]<=-90 || bounds[1]>=90)
    return NO;

   double ratio=sin(angle)/cos(latitude/degrees);

   if(!(ratio<1))
    return NO;

   double longitudeSpan=asin(ratio)*degrees*(1+margin)+margin;

   if(longitude-longitudeSpan<-180 || longitude+longitudeSpan>180)
    return NO;

   bounds[2]=longitude-longitudeSpan;
   bounds[3]=longitude+longitudeSpan;
   return YES;
}

/* The bounding box of the circle of radius metres around a point, as a
   condition on its columns: rows outside it are farther, so it may be
   added to a comparison that keeps only nearer ones, and an index over the
   columns serves it.  nil where it covers the Earth. */
static NSString *distanceBoundingBox(NSString *latitudeColumn,NSString *longitudeColumn,double latitude,double longitude,double radius){
   double bounds[4];
   int    longitudes=distanceBounds(latitude,longitude,radius,bounds);

   if(longitudes<0)
    return nil;

   NSString *box=[NSString stringWithFormat:@"%@ BETWEEN %@ AND %@",latitudeColumn,sqlDoubleLiteral(bounds[0]),sqlDoubleLiteral(bounds[1])];

   if(!longitudes)
    return box;

   return [NSString stringWithFormat:@"%@ AND %@ BETWEEN %@ AND %@",box,longitudeColumn,
                                     sqlDoubleLiteral(bounds[2]),sqlDoubleLiteral(bounds[3])];
}

static NSAttributeDescription *distanceAttribute(void){
   static NSAttributeDescription *attribute=nil;

   @synchronized([NSAttributeDescription class]){
    if(attribute==nil){
     attribute=[[NSAttributeDescription alloc] init];
     [attribute setName:@"distance"];
     [attribute setAttributeType:NSDoubleAttributeType];
    }
   }
   return attribute;
}

/* ------------------------------------------------------------------ */
#pragma mark - Naming helpers (the SQLite store's schema names)
/* ------------------------------------------------------------------ */

static NSString *columnNameForProperty(NSString *propertyName){
   return [@"Z" stringByAppendingString:[propertyName uppercaseString]];
}

static NSEntityDescription *rootEntity(NSEntityDescription *entity){
   NSEntityDescription *check=entity;

   while([check superentity]!=nil)
    check=[check superentity];

   return check;
}

static NSString *tableNameForEntity(NSEntityDescription *entity){
   return [@"Z" stringByAppendingString:[[rootEntity(entity) name] uppercaseString]];
}

/* Every identifier this store emits is quoted, so the upper-case names
   survive PostgreSQL's habit of folding unquoted identifiers to lower case.
   A quote inside the name is doubled, as SQL requires: these names come from
   the model rather than from user input, but a model is free to contain one
   and the alternative is emitting broken SQL. */
static NSString *quoted(NSString *identifier){
   return [NSString stringWithFormat:@"\"%@\"",[identifier stringByReplacingOccurrencesOfString:@"\"" withString:@"\"\""]];
}

/* The hidden column keeping an ordered to-many's order. */
static NSString *orderColumnForRelationship(NSRelationshipDescription *relationship){
   return [NSString stringWithFormat:@"Z_FOK_%@",[[relationship name] uppercaseString]];
}

/* Whether a relationship is its own inverse - "friends" whose inverse is
   "friends".  Both sides of its join table are then the same
   relationship, so the column names made from it, below, would collide;
   the names that avoid that are the ones Apple's own store uses. */
static BOOL relationshipIsReflexive(NSRelationshipDescription *relationship){
   NSRelationshipDescription *inverse=[relationship inverseRelationship];

   if(inverse==nil)
    return NO;

   return [[inverse name] isEqualToString:[relationship name]] &&
          [[[inverse entity] name] isEqualToString:[[relationship entity] name]];
}

/* The order column of the side a join row's member is on: the inverse
   relationship's, or FOK_REFLEXIVE where the inverse is the relationship
   itself and that name is already taken. */
static NSString *memberOrderColumnForRelationship(NSRelationshipDescription *relationship){
   if(relationshipIsReflexive(relationship))
    return @"FOK_REFLEXIVE";

   return orderColumnForRelationship([relationship inverseRelationship]);
}

/* The entity of entity's chain that declares the property name: the
   highest that has it. */
static NSEntityDescription *declaringEntity(NSEntityDescription *entity,NSString *name){
   NSRange dot=[name rangeOfString:@"."];

   /* An element of a composite is declared where its composite is. */
   if(dot.location!=NSNotFound)
    name=[name substringToIndex:dot.location];
   while([entity superentity]!=nil && [[[entity superentity] propertiesByName] objectForKey:name]!=nil)
    entity=[entity superentity];

   return entity;
}

/* Whether property is a composite attribute (NSCompositeAttributeDescription,
   macOS 14 and later): the class is looked up rather than linked, so that
   the store loads where Core Data has none. */
static BOOL isCompositeAttribute(id property){
   static Class composite=Nil;
   static BOOL  looked=NO;

   if(!looked){
    composite=NSClassFromString(@"NSCompositeAttributeDescription");
    looked=YES;
   }
   return composite!=Nil && [property isKindOfClass:composite];
}

/* The elements of a composite attribute that have columns, by the key
   path of each from the object, depth first: "location.latitude" ->
   latitude's description.  A composite within a composite is its own
   elements' columns, not one of its own. */
static void collectCompositeLeaves(NSAttributeDescription *composite,NSString *prefix,NSMutableArray *keys,NSMutableArray *elements){
   for(NSAttributeDescription *element in [(id)composite elements]){
    NSString *key=[NSString stringWithFormat:@"%@.%@",prefix,[element name]];

    if(isCompositeAttribute(element))
     collectCompositeLeaves((NSAttributeDescription *)element,key,keys,elements);
    else {
     [keys addObject:key];
     [elements addObject:element];
    }
   }
}

/* Whether a name of columnPropertiesForEntityChain's is an element's key
   path: no property's own name has a dot. */
static BOOL isCompositeLeafKey(NSString *name){
   return [name rangeOfString:@"."].location!=NSNotFound;
}

/* Whether a property is an attribute with a column of its own: a
   composite has its elements' columns instead, so a request that names it
   whole is not written as SQL. */
static BOOL attributeHasColumn(NSPropertyDescription *property){
   return [property isKindOfClass:[NSAttributeDescription class]] && !isCompositeAttribute(property);
}

/* Whether a property has a column of its own: a stored attribute, or a
   to-one's foreign key. */
static BOOL propertyHasColumn(NSPropertyDescription *property){
   if([property isTransient])
    return NO;
   if([property isKindOfClass:[NSAttributeDescription class]])
    return YES;
   return [property isKindOfClass:[NSRelationshipDescription class]] && ![(NSRelationshipDescription *)property isToMany];
}

static void assignColumnsOfEntity(NSEntityDescription *entity,NSMutableSet *taken,NSMutableDictionary *byKey,NSMutableArray *list){
   NSDictionary *byName=[entity propertiesByName];
   NSDictionary *inherited=[[entity superentity] propertiesByName];

   for(NSString *name in [[byName allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    NSPropertyDescription *property=[byName objectForKey:name];

    if([inherited objectForKey:name]!=nil || !propertyHasColumn(property))
     continue;

    /* A composite is a column for each of its elements, named after the
       element alone, as Apple's SQLite store names them:
       "location.latitude" is ZLATITUDE. */
    NSMutableArray *keys=[NSMutableArray arrayWithObject:name];
    NSMutableArray *described=[NSMutableArray arrayWithObject:property];
    NSUInteger      i;

    if(isCompositeAttribute(property)){
     [keys removeAllObjects];
     [described removeAllObjects];
     collectCompositeLeaves((NSAttributeDescription *)property,name,keys,described);
    }

    for(i=0;i<[keys count];i++){
     NSString              *key=[keys objectAtIndex:i];
     NSPropertyDescription *columnProperty=[described objectAtIndex:i];
     NSString              *base=columnNameForProperty([columnProperty name]);
     NSString              *column=base;
     NSUInteger             suffix=1;

     while([taken containsObject:column])
      column=[base stringByAppendingFormat:@"%lu",(unsigned long)suffix++];

     [taken addObject:column];
     [byKey setObject:column forKey:[NSString stringWithFormat:@"%@.%@",[entity name],key]];
     /* An element's entry says whose it is and by what key path. */
     if(columnProperty!=property)
      [list addObject:[NSArray arrayWithObjects:column,columnProperty,property,key,nil]];
     else
      [list addObject:[NSArray arrayWithObjects:column,property,nil]];
    }
   }

   NSSortDescriptor *byEntityName=[NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES];

   for(NSEntityDescription *subentity in [[entity subentities] sortedArrayUsingDescriptors:[NSArray arrayWithObject:byEntityName]])
    assignColumnsOfEntity(subentity,taken,byKey,list);
}

static char CDColumnsOfTableKey;

/* The columns of the table of entity's root, as Apple's store names them
   (and the SQLite store): one table holds an entity and all its
   subentities, and siblings may each declare a property of one name.  The
   first of them - in the table's entities depth first, siblings by name,
   each one's properties by name - is Z<NAME>, each later one the first of
   Z<NAME>1, Z<NAME>2, ... still free.  "byKey" is each column by
   "<declaring entity>.<property>", "list" the columns and their properties
   in that order.  Worked out once and kept on the root entity, a model in
   use being fixed. */
static NSDictionary *columnsOfTable(NSEntityDescription *entity){
   NSEntityDescription *root=rootEntity(entity);
   NSDictionary        *columns=objc_getAssociatedObject(root,&CDColumnsOfTableKey);

   if(columns!=nil)
    return columns;

   @synchronized(root){
    columns=objc_getAssociatedObject(root,&CDColumnsOfTableKey);
    if(columns==nil){
     NSMutableSet        *taken=[NSMutableSet setWithObjects:@"Z_PK",@"Z_ENT",@"Z_OPT",nil];
     NSMutableDictionary *byKey=[NSMutableDictionary dictionary];
     NSMutableArray      *list=[NSMutableArray array];

     assignColumnsOfEntity(root,taken,byKey,list);
     columns=[NSDictionary dictionaryWithObjectsAndKeys:byKey,@"byKey",list,@"list",nil];
     objc_setAssociatedObject(root,&CDColumnsOfTableKey,columns,OBJC_ASSOCIATION_RETAIN);
    }
   }
   return columns;
}

/* The column of the property name of entity (its own or inherited). */
static NSString *columnOf(NSEntityDescription *entity,NSString *name){
   NSString *key=[NSString stringWithFormat:@"%@.%@",[declaringEntity(entity,name) name],name];
   NSString *column=[[columnsOfTable(entity) objectForKey:@"byKey"] objectForKey:key];

   return (column!=nil)?column:columnNameForProperty(name);
}

static NSString *columnOfProperty(NSPropertyDescription *property){
   return columnOf([property entity],[property name]);
}

/* The order of an ordered to-many kept by a foreign key: a column beside
   the foreign key on the destination's table, named after it, as Apple's
   store names it - Z_FOK_UNIT beside ZUNIT, Z_FOK_UNIT1 beside ZUNIT1. */
static NSString *foreignKeyOrderColumn(NSRelationshipDescription *relationship){
   return [@"Z_FOK_" stringByAppendingString:[columnOfProperty([relationship inverseRelationship]) substringFromIndex:1]];
}

/* The order column a store made before it named it so: after the to-many. */
static NSString *legacyForeignKeyOrderColumn(NSRelationshipDescription *relationship){
   return orderColumnForRelationship(relationship);
}

static long long primaryKeyFromReferenceObject(id referenceObject){
   NSString *string=[referenceObject description];

   if([string hasPrefix:@"p"])
    string=[string substringFromIndex:1];

   return [string longLongValue];
}

static NSString *referenceObjectForPrimaryKey(long long primaryKey){
   return [NSString stringWithFormat:@"%lld",primaryKey];
}

/* [entity _isKindOfEntity:] is private to the framework; the public
   equivalent is a walk up the superentity chain. */
static BOOL entityIsKindOfEntity(NSEntityDescription *entity,NSEntityDescription *other){
   for(NSEntityDescription *check=entity;check!=nil;check=[check superentity])
    if([[check name] isEqualToString:[other name]])
     return YES;

   return NO;
}

/* Properties of entity including inherited ones; transient properties are
   never persisted. */
static void collectPropertiesOfEntityChain(NSEntityDescription *entity,NSMutableDictionary *result){
   for(NSEntityDescription *check=entity;check!=nil;check=[check superentity])
    for(NSPropertyDescription *property in [check properties])
     if(![property isTransient] && [result objectForKey:[property name]]==nil)
      [result setObject:property forKey:[property name]];
}

static NSDictionary *propertiesForEntityChain(NSEntityDescription *entity){
   NSMutableDictionary *result=[NSMutableDictionary dictionary];

   collectPropertiesOfEntityChain(entity,result);

   return result;
}

/* The properties of entity's row as its columns have them: as
   propertiesForEntityChain, but with each composite attribute in place of
   its elements, each by its key path ("location.latitude"). */
static NSDictionary *columnPropertiesForEntityChain(NSEntityDescription *entity){
   NSDictionary        *chain=propertiesForEntityChain(entity);
   NSMutableDictionary *result=[NSMutableDictionary dictionaryWithCapacity:[chain count]];

   for(NSString *name in chain){
    NSPropertyDescription *property=[chain objectForKey:name];

    if(isCompositeAttribute(property)){
     NSMutableArray *keys=[NSMutableArray array];
     NSMutableArray *elements=[NSMutableArray array];

     collectCompositeLeaves((NSAttributeDescription *)property,name,keys,elements);
     [result addEntriesFromDictionary:[NSDictionary dictionaryWithObjects:elements forKeys:keys]];
    }
    else
     [result setObject:property forKey:name];
   }
   return result;
}

/* How many of a key path's segments, from entity, are relationships to
   walk before what it names: the segments before a composite attribute,
   whose element the rest names ("location.latitude", or
   "place.location.latitude" after one), or all but the last. */
static NSUInteger relationshipHopsOfKeyPath(NSEntityDescription *entity,NSArray *segments){
   NSEntityDescription *at=entity;
   NSUInteger           i;

   for(i=0;i+1<[segments count];i++){
    NSPropertyDescription *step=[propertiesForEntityChain(at) objectForKey:[segments objectAtIndex:i]];

    if(isCompositeAttribute(step))
     return i;
    if(![step isKindOfClass:[NSRelationshipDescription class]] || [(NSRelationshipDescription *)step destinationEntity]==nil)
     break;
    at=[(NSRelationshipDescription *)step destinationEntity];
   }
   return [segments count]-1;
}

/* A value read from a composite's element column put where its key path
   says, in values: "location.latitude" in the dictionary of "location",
   made as it is needed. */
static void setCompositeLeafValue(NSMutableDictionary *values,NSString *keyPath,id value){
   NSArray             *keys=[keyPath componentsSeparatedByString:@"."];
   NSMutableDictionary *into=values;
   NSUInteger           i;

   for(i=0;i+1<[keys count];i++){
    NSMutableDictionary *next=[into objectForKey:[keys objectAtIndex:i]];

    if(next==nil){
     next=[NSMutableDictionary dictionary];
     [into setObject:next forKey:[keys objectAtIndex:i]];
    }
    into=next;
   }
   [into setObject:value forKey:[keys lastObject]];
}

/* The dictionaries setCompositeLeafValue made, made immutable, as the
   value of a composite is. */
static id immutableCompositeValue(id value){
   if(![value isKindOfClass:[NSMutableDictionary class]])
    return value;

   NSMutableDictionary *result=[NSMutableDictionary dictionaryWithCapacity:[value count]];

   for(NSString *key in value)
    [result setObject:immutableCompositeValue([value objectForKey:key]) forKey:key];
   return [NSDictionary dictionaryWithDictionary:result];
}

/* Properties stored in the root table: every property of every entity in the
   subtree rooted at entity. */
static void collectPropertiesOfEntitySubtree(NSEntityDescription *entity,NSMutableDictionary *result){
   for(NSPropertyDescription *property in [entity properties])
    if(![property isTransient] && [result objectForKey:[property name]]==nil)
     [result setObject:property forKey:[property name]];

   for(NSEntityDescription *subentity in [entity subentities])
    collectPropertiesOfEntitySubtree(subentity,result);
}

static BOOL relationshipUsesJoinTable(NSRelationshipDescription *relationship){
   NSRelationshipDescription *inverse=[relationship inverseRelationship];

   return [relationship isToMany] && (inverse==nil || [inverse isToMany]);
}

/* A derived attribute that plainly copies another attribute of the same
   table becomes a stored generated column, as it does in the SQLite store.
   The private -_generatedColumnSourceName is not available here, so the
   same shape is recognized from the public derivation expression: a
   single-segment key path naming an attribute of this entity.  Every other
   derivation form is written as an ordinary column. */
static NSString *generatedColumnSourceName(NSAttributeDescription *attribute,NSEntityDescription *entity){
   if(![attribute isKindOfClass:[NSDerivedAttributeDescription class]])
    return nil;

   NSExpression *expression=[(NSDerivedAttributeDescription *)attribute derivationExpression];

   if(expression==nil || [expression expressionType]!=NSKeyPathExpressionType)
    return nil;

   NSString *keyPath=[expression keyPath];

   if(keyPath==nil || [keyPath rangeOfString:@"."].location!=NSNotFound)
    return nil;

   NSMutableDictionary *properties=[NSMutableDictionary dictionary];

   collectPropertiesOfEntitySubtree(rootEntity(entity),properties);

   NSPropertyDescription *source=[properties objectForKey:keyPath];

   if(![source isKindOfClass:[NSAttributeDescription class]] ||
      [source isKindOfClass:[NSDerivedAttributeDescription class]])
    return nil;

   return keyPath;
}

/* ------------------------------------------------------------------ */
#pragma mark - Transformable values (public API only)
/* ------------------------------------------------------------------ */

/* -[NSAttributeDescription _dataFromTransformableValue:] and its inverse are
   private to the framework; these reproduce them through the public
   valueTransformerName.

   The non-secure keyed archiving calls below are deprecated on macOS but are
   exactly what the framework's own transformable attributes use: matching it
   is what makes a model readable from either store, so the warning is turned
   off here rather than the behavior changed. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static BOOL isUnarchiveFromDataTransformerName(NSString *name){
   return [name isEqualToString:@"NSKeyedUnarchiveFromData"] ||
          [name isEqualToString:@"NSUnarchiveFromData"] ||
          [name isEqualToString:@"NSSecureUnarchiveFromData"] ||
          [name isEqualToString:@"NSKeyedUnarchiveFromDataTransformer"] ||
          [name isEqualToString:@"NSSecureUnarchiveFromDataTransformer"];
}

static NSData *dataFromTransformableValue(NSAttributeDescription *attribute,id value){
   if(value==nil)
    return nil;

   NSString *name=[attribute valueTransformerName];

   if(name==nil || isUnarchiveFromDataTransformerName(name))
    return [NSKeyedArchiver archivedDataWithRootObject:value];

   NSValueTransformer *transformer=[NSValueTransformer valueTransformerForName:name];

   if(transformer==nil){
    NSLog(@"No NSValueTransformer registered with name %@ for attribute %@",name,[attribute name]);
    return nil;
   }

   /* A registered transformer that is itself an unarchiving transformer
      (data to object) is applied in reverse. */
   if(isUnarchiveFromDataTransformerName(NSStringFromClass([transformer class])))
    return [transformer reverseTransformedValue:value];

   id transformed=[transformer transformedValue:value];

   if(![transformed isKindOfClass:[NSData class]]){
    NSLog(@"Value transformer %@ for attribute %@ did not produce NSData",name,[attribute name]);
    return nil;
   }

   return transformed;
}

static id transformableValueFromData(NSAttributeDescription *attribute,NSData *data){
   if(data==nil)
    return nil;

   NSString *name=[attribute valueTransformerName];

   if(name==nil || isUnarchiveFromDataTransformerName(name))
    return [NSKeyedUnarchiver unarchiveObjectWithData:data];

   NSValueTransformer *transformer=[NSValueTransformer valueTransformerForName:name];

   if(transformer==nil){
    NSLog(@"No NSValueTransformer registered with name %@ for attribute %@",name,[attribute name]);
    return nil;
   }

   if(isUnarchiveFromDataTransformerName(NSStringFromClass([transformer class])))
    return [transformer transformedValue:data];

   if([[transformer class] allowsReverseTransformation])
    return [transformer reverseTransformedValue:data];

   return nil;
}

#pragma clang diagnostic pop

/* ------------------------------------------------------------------ */
#pragma mark - Regular expressions
/* ------------------------------------------------------------------ */

/* MATCHES is ICU's regular expression, matched against the whole string,
   with "." matching line terminators too and ^ and $ matching at line
   boundaries (Apple's NSPredicate, observed on macOS 2026-09-28: ".*^b"
   matches "a\nb").  An empty pattern matches nothing.

   PostgreSQL's (ARE) and PCRE2 (MariaDB's REGEXP) agree with ICU on most of
   the syntax and differ on details that change which strings match: what
   "." does at a line terminator, and what \d, \s and \w mean outside ASCII.
   So a pattern is not passed through but rewritten, from a part of ICU's
   syntax whose meaning can be spelled out exactly in the other two:

     literal characters, and punctuation escaped with a backslash; \n \t \r \f
     .  (any character, and \r\n as one)
     [...] and [^...] of literal characters and ranges between them
     * + ? {n} {n,} {n,m}, and their lazy forms (a trailing ?)
     ( ), (?: ), (?= ) and (?! )
     |
     \A, \z, and \Z (the end, or before a final line terminator)
     a leading (?s), which changes nothing

   Anything else makes the whole pattern untranslatable, and the comparison
   is evaluated in memory, which is what happened to every MATCHES before:
   \d \s \w \b \p{...}, lookbehind, backreferences, possessive quantifiers,
   nested sets and set operations, other inline flags - and ^ and $, whose
   multiline meaning is fiddly at a \r\n and not what gnustep-base's
   NSPredicate gives them, which is not multiline. */

/* ICU's line terminators, which \Z may stand before at the end.  \r\n
   counts as one. */
static NSString *CDSQLLineTerminatorClass(CDSQLRegularExpressionSyntax syntax){
   if(syntax==CDSQLRegularExpressionPostgreSQL)
    return @"[\\n\\v\\f\\r\\u0085\\u2028\\u2029]";

   return @"[\\n\\x{0B}\\f\\r\\x{85}\\x{2028}\\x{2029}]";
}

typedef struct {
   unichar                      *characters;
   NSUInteger                    length;
   NSUInteger                    position;
   CDSQLRegularExpressionSyntax  syntax;
   NSUInteger                    maximumRepeat;
} CDSQLPatternReader;

static NSString *CDSQLRewriteAlternation(CDSQLPatternReader *reader);

static BOOL CDSQLAtEnd(CDSQLPatternReader *reader){
   return reader->position>=reader->length;
}

static unichar CDSQLPeek(CDSQLPatternReader *reader,NSUInteger ahead){
   return (reader->position+ahead<reader->length)?reader->characters[reader->position+ahead]:0;
}

/* A character as a literal in the output, outside brackets or inside. */
static NSString *CDSQLLiteral(unichar c,BOOL inBrackets){
   NSString *specials=inBrackets?@"\\]^-[":@"\\.^$|?*+()[]{}";

   if(c=='\n') return @"\\n";
   if(c=='\t') return @"\\t";
   if(c=='\r') return @"\\r";
   if(c=='\f') return @"\\f";
   /* Other control characters, and half of a character outside the Basic
      Multilingual Plane, which a quantifier after it would split. */
   if(c<0x20 || c==0x7F || (c>=0xD800 && c<=0xDFFF)) return nil;
   if([specials rangeOfString:[NSString stringWithCharacters:&c length:1]].location!=NSNotFound)
    return [NSString stringWithFormat:@"\\%C",c];
   return [NSString stringWithCharacters:&c length:1];
}

/* The character an escape names as a literal: \n and the like, or
   punctuation; 0 for any other escape. */
static unichar CDSQLEscapedLiteral(unichar c){
   switch(c){
    case 'n': return '\n';
    case 't': return '\t';
    case 'r': return '\r';
    case 'f': return '\f';
   }
   if(c<0x80 && !isalnum((int)c) && c>=0x21 && c!=0x7F)
    return c;
   return 0;
}

/* One member of a bracket expression, as the character it stands for; 0
   when it is not a plain one. */
static unichar CDSQLBracketCharacter(CDSQLPatternReader *reader){
   unichar c=CDSQLPeek(reader,0);

   if(c=='\\'){
    unichar literal=CDSQLEscapedLiteral(CDSQLPeek(reader,1));

    if(literal!=0)
     reader->position+=2;
    return literal;
   }
   /* Characters ICU gives a meaning inside a set, or might. */
   if(c==0 || c=='[' || c==']' || c=='-' || c=='&' || c=='^' || c=='$' || c=='{' || c=='}' || c==':')
    return 0;
   reader->position++;
   return c;
}

static NSString *CDSQLRewriteBrackets(CDSQLPatternReader *reader){
   NSMutableString *result=[NSMutableString stringWithString:@"["];

   reader->position++;   /* [ */
   if(CDSQLPeek(reader,0)=='^'){
    [result appendString:@"^"];
    reader->position++;
   }
   if(CDSQLPeek(reader,0)==']')
    return nil;

   while(!CDSQLAtEnd(reader) && CDSQLPeek(reader,0)!=']'){
    unichar low=CDSQLBracketCharacter(reader);

    NSString *lowLiteral=(low!=0)?CDSQLLiteral(low,YES):nil;

    if(lowLiteral==nil)
     return nil;
    [result appendString:lowLiteral];

    if(CDSQLPeek(reader,0)=='-' && CDSQLPeek(reader,1)!=']'){
     reader->position++;
     unichar high=CDSQLBracketCharacter(reader);

     NSString *highLiteral=(high!=0 && high>=low)?CDSQLLiteral(high,YES):nil;

     if(highLiteral==nil)
      return nil;
     [result appendFormat:@"-%@",highLiteral];
    }
   }
   if(CDSQLAtEnd(reader))
    return nil;
   reader->position++;   /* ] */
   [result appendString:@"]"];
   return result;
}

/* {n}, {n,}, {n,m}; NO for anything else, or bounds past what the target
   takes. */
static BOOL CDSQLReadBounds(CDSQLPatternReader *reader,NSMutableString *into){
   NSUInteger start=reader->position;
   NSUInteger low=0,high=0;
   BOOL       sawComma=NO,sawHigh=NO,sawLow=NO;

   reader->position++;   /* { */
   while(!CDSQLAtEnd(reader) && isdigit((int)CDSQLPeek(reader,0)) && CDSQLPeek(reader,0)<0x80){
    low=low*10+(CDSQLPeek(reader,0)-'0');
    sawLow=YES;
    reader->position++;
    if(low>reader->maximumRepeat) return NO;
   }
   if(CDSQLPeek(reader,0)==','){
    sawComma=YES;
    reader->position++;
    while(!CDSQLAtEnd(reader) && isdigit((int)CDSQLPeek(reader,0)) && CDSQLPeek(reader,0)<0x80){
     high=high*10+(CDSQLPeek(reader,0)-'0');
     sawHigh=YES;
     reader->position++;
     if(high>reader->maximumRepeat) return NO;
    }
   }
   if(!sawLow || CDSQLPeek(reader,0)!='}' || (sawHigh && high<low))
    return NO;
   reader->position++;   /* } */
   [into appendString:[NSString stringWithCharacters:reader->characters+start length:reader->position-start]];
   return YES;
}

/* An atom, and the quantifier after it if any. */
static NSString *CDSQLRewritePiece(CDSQLPatternReader *reader){
   unichar          c=CDSQLPeek(reader,0);
   NSString        *atom=nil;
   BOOL             quantifiable=YES;
   CDSQLRegularExpressionSyntax syntax=reader->syntax;
   NSString        *end=(syntax==CDSQLRegularExpressionPostgreSQL)?@"\\Z":@"\\z";

   if(c=='('){
    NSString *opening=@"(";

    reader->position++;
    if(CDSQLPeek(reader,0)=='?'){
     unichar kind=CDSQLPeek(reader,1);

     if(kind==':') opening=@"(?:";
     else if(kind=='='){ opening=@"(?="; quantifiable=NO; }
     else if(kind=='!'){ opening=@"(?!"; quantifiable=NO; }
     else return nil;
     reader->position+=2;
    }
    NSString *inner=CDSQLRewriteAlternation(reader);

    if(inner==nil || CDSQLPeek(reader,0)!=')')
     return nil;
    reader->position++;
    atom=[NSString stringWithFormat:@"%@%@)",opening,inner];
   }
   else if(c=='['){
    atom=CDSQLRewriteBrackets(reader);
   }
   else if(c=='.'){
    reader->position++;
    /* Any character, and \r\n as one: ICU's "." takes both halves of a
       \r\n or neither ("a.\n" does not match "a\r\n", "a.." does).  Both
       targets' [^\r] matches a newline, PostgreSQL's in its default mode
       and PCRE2's always. */
    atom=@"(?:\\r\\n|\\r(?!\\n)|[^\\r])";
   }
   else if(c=='^' || c=='$'){
    return nil;
   }
   else if(c=='\\'){
    unichar next=CDSQLPeek(reader,1);

    reader->position+=2;
    if(next=='A'){ atom=@"\\A"; quantifiable=NO; }
    else if(next=='z'){ atom=end; quantifiable=NO; }
    else if(next=='Z'){
     atom=[NSString stringWithFormat:@"(?=(?:\\r\\n|%@)?%@)",CDSQLLineTerminatorClass(syntax),end];
     quantifiable=NO;
    }
    else {
     unichar literal=CDSQLEscapedLiteral(next);

     atom=(literal!=0)?CDSQLLiteral(literal,NO):nil;
    }
   }
   else if(c=='*' || c=='+' || c=='?' || c=='{' || c=='}' || c==']'){
    return nil;
   }
   else {
    reader->position++;
    atom=CDSQLLiteral(c,NO);
   }

   if(atom==nil)
    return nil;

   unichar q=CDSQLPeek(reader,0);

   if(q!='*' && q!='+' && q!='?' && q!='{')
    return atom;
   if(!quantifiable)
    return nil;

   NSMutableString *result=[NSMutableString stringWithString:atom];

   if(q=='{'){
    if(!CDSQLReadBounds(reader,result))
     return nil;
   }
   else {
    [result appendFormat:@"%C",q];
    reader->position++;
   }
   if(CDSQLPeek(reader,0)=='?'){
    [result appendString:@"?"];
    reader->position++;
   }
   /* Possessive, or a quantifier on a quantifier. */
   q=CDSQLPeek(reader,0);
   if(q=='+' || q=='*' || q=='?' || q=='{')
    return nil;
   return result;
}

static NSString *CDSQLRewriteAlternation(CDSQLPatternReader *reader){
   NSMutableString *result=[NSMutableString string];

   while(YES){
    while(!CDSQLAtEnd(reader) && CDSQLPeek(reader,0)!='|' && CDSQLPeek(reader,0)!=')'){
     NSString *piece=CDSQLRewritePiece(reader);

     if(piece==nil)
      return nil;
     [result appendString:piece];
    }
    if(CDSQLPeek(reader,0)!='|')
     return result;
    reader->position++;
    [result appendString:@"|"];
   }
}

/* ------------------------------------------------------------------ */
#pragma mark - Running statements
/* ------------------------------------------------------------------ */

@implementation CDSQLStore (CDSQLStatements)
/* (declared in the main interface; implemented here to keep the engine
   beside the driver hooks it calls) */

/* The rules for retrying, which are the same whichever database is at the
   other end: a statement issued inside a transaction is never replayed,
   because the transaction it belonged to is gone and repeating one
   statement of it would write a fragment of a save; and COMMIT and ROLLBACK
   are never replayed, because an empty COMMIT on a fresh connection
   succeeds and would report a save that never happened.
 
   The store tracks its own transaction rather than asking the driver after
   the fact: a dropped connection cannot say what was open when it died. */
-(id<CDSQLResult>)execute:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
   return [self _execute:sql parameters:parameters prepared:NO error:error];
}

/* The same, through a statement the driver may prepare once and keep. */
-(id<CDSQLResult>)executePrepared:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
   return [self _execute:sql parameters:parameters prepared:YES error:error];
}

-(id<CDSQLResult>)_execute:(NSString *)sql parameters:(NSArray *)parameters prepared:(BOOL)prepared error:(NSError **)error {
   BOOL             opens=[sql isEqualToString:@"BEGIN"];
   BOOL             closes=([sql isEqualToString:@"COMMIT"] || [sql isEqualToString:@"ROLLBACK"]);
   BOOL             retryable=(!_inTransaction && !closes);
   NSError         *attemptError=nil;
   id<CDSQLResult>  result=prepared?[self runPreparedSQL:sql parameters:parameters error:&attemptError]
                                   :[self runSQL:sql parameters:parameters error:&attemptError];

   if(result==nil && retryable && [self connectionIsLost] && [self reopenConnectionWithError:NULL])
    result=prepared?[self runPreparedSQL:sql parameters:parameters error:&attemptError]
                   :[self runSQL:sql parameters:parameters error:&attemptError];

   /* A transaction ends whether or not its COMMIT or ROLLBACK got through:
      if the connection died, the server has already rolled it back. */
   if(closes)
    _inTransaction=NO;
   else if(opens && result!=nil)
    _inTransaction=YES;

   if(result==nil && error!=NULL)
    *error=attemptError;

   return result;
}

-(BOOL)command:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
   return ([self execute:sql parameters:parameters error:error]!=nil);
}

-(BOOL)command:(NSString *)sql parameters:(NSArray *)parameters affected:(long long *)affected error:(NSError **)error {
   if(![self command:sql parameters:parameters error:error])
    return NO;

   if(affected!=NULL)
    *affected=[self rowsAffected];

   return YES;
}

-(BOOL)preparedCommand:(NSString *)sql parameters:(NSArray *)parameters affected:(long long *)affected error:(NSError **)error {
   if([self executePrepared:sql parameters:parameters error:error]==nil)
    return NO;

   if(affected!=NULL)
    *affected=[self rowsAffected];

   return YES;
}

/* A dialect that cannot update rows many at once has them updated one at
   a time. */
-(NSString *)batchUpdateSQLForTable:(NSString *)table columns:(NSArray *)columns columnTypes:(NSArray *)types rows:(NSUInteger)rows {
   return nil;
}

/* A driver that cannot prepare statements runs them as any other. */
-(id<CDSQLResult>)runPreparedSQL:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
   return [self runSQL:sql parameters:parameters error:error];
}

-(BOOL)tableExists:(NSString *)name {
   id<CDSQLResult> result=[self execute:[self tableExistsSQL] parameters:[NSArray arrayWithObject:name] error:NULL];

   return (result!=nil && [result rowCount]>0);
}

/* The bookkeeping tables are described in the same terms as a model's
   columns, so a dialect that spells "integer" or "bytea" its own way needs
   to say so only once. */
-(NSString *)_integerType {
   return [self columnTypeForAttributeType:NSInteger32AttributeType];
}

-(NSString *)_bigIntegerType {
   return [self columnTypeForAttributeType:NSInteger64AttributeType];
}

-(NSString *)_textType {
   return [self columnTypeForAttributeType:NSStringAttributeType];
}

-(NSString *)_blobType {
   return [self columnTypeForAttributeType:NSBinaryDataAttributeType];
}

-(NSString *)_doubleType {
   return [self columnTypeForAttributeType:NSDoubleAttributeType];
}

-(NSString *)quoted:(NSString *)identifier {
   return quoted(identifier);
}

-(NSString *)wholeStringRegularExpression:(NSString *)pattern syntax:(CDSQLRegularExpressionSyntax)syntax {
   NSUInteger          length=[pattern length];

   if(length==0)
    return nil;   /* matches nothing, which is not what an empty pattern elsewhere does */

   unichar            *characters=malloc(sizeof(unichar)*(length+1));
   CDSQLPatternReader  reader;
   NSString           *body;

   [pattern getCharacters:characters range:NSMakeRange(0,length)];
   reader.characters=characters;
   reader.length=length;
   reader.position=0;
   reader.syntax=syntax;
   /* PostgreSQL's RE_DUP_MAX; PCRE2 takes up to 65535. */
   reader.maximumRepeat=(syntax==CDSQLRegularExpressionPostgreSQL)?255:65535;

   if(length>=4 && characters[0]=='(' && characters[1]=='?' && characters[2]=='s' && characters[3]==')')
    reader.position=4;

   body=CDSQLRewriteAlternation(&reader);
   if(body!=nil && !CDSQLAtEnd(&reader))
    body=nil;   /* an unbalanced ) */
   free(characters);

   if(body==nil)
    return nil;

   /* The whole string, as MATCHES matches it.  PCRE2's flags are reset
      first, since a server may set defaults of its own (MariaDB's
      default_regex_flags): x would make spaces insignificant, i case
      insignificant. */
   if(syntax==CDSQLRegularExpressionPostgreSQL)
    return [NSString stringWithFormat:@"\\A(?:%@)\\Z",body];
   return [NSString stringWithFormat:@"(?-imsx)\\A(?:%@)\\z",body];
}

-(NSString *)schemaName {
   return _schemaName;
}

-(long long)creationLockKey {
   return [self lockKeyForName:[self schemaName]];
}

-(long long)lockKeyForName:(NSString *)name {
   return advisoryLockKeyForSchema(name);
}

@end

/* ------------------------------------------------------------------ */
#pragma mark - Arrays of values
/* ------------------------------------------------------------------ */

/* A Transformable attribute whose userInfo names an element type under
   CDArrayElementType holds an array of values of that type, which the
   store keeps as JSON rather than as an archive, so that a predicate can
   ask inside it.  The marker is userInfo, which Apple's Core Data carries
   and ignores: there the attribute stays the archive it always was.  The
   element types are the attribute types, named as a model file names
   them. */
static NSString * const CDArrayElementTypeKey=@"CDArrayElementType";

static NSAttributeType arrayElementTypeNamed(id name){
   static NSDictionary *types=nil;

   if(types==nil)
    types=[[NSDictionary alloc] initWithObjectsAndKeys:
       [NSNumber numberWithUnsignedInteger:NSStringAttributeType],@"String",
       [NSNumber numberWithUnsignedInteger:NSInteger16AttributeType],@"Integer 16",
       [NSNumber numberWithUnsignedInteger:NSInteger32AttributeType],@"Integer 32",
       [NSNumber numberWithUnsignedInteger:NSInteger64AttributeType],@"Integer 64",
       [NSNumber numberWithUnsignedInteger:NSDoubleAttributeType],@"Double",
       [NSNumber numberWithUnsignedInteger:NSFloatAttributeType],@"Float",
       [NSNumber numberWithUnsignedInteger:NSDecimalAttributeType],@"Decimal",
       [NSNumber numberWithUnsignedInteger:NSBooleanAttributeType],@"Boolean",
       [NSNumber numberWithUnsignedInteger:NSDateAttributeType],@"Date",
       [NSNumber numberWithUnsignedInteger:NSUUIDAttributeType],@"UUID",
       nil];

   if(![name isKindOfClass:[NSString class]])
    return NSUndefinedAttributeType;

   NSNumber *type=[types objectForKey:name];

   return (type!=nil)?(NSAttributeType)[type unsignedIntegerValue]:NSUndefinedAttributeType;
}

/* The element type of an array attribute, or NSUndefinedAttributeType for
   any other property. */
static NSAttributeType arrayElementType(NSPropertyDescription *property){
   if(![property isKindOfClass:[NSAttributeDescription class]] ||
      [(NSAttributeDescription *)property attributeType]!=NSTransformableAttributeType)
    return NSUndefinedAttributeType;

   return arrayElementTypeNamed([[property userInfo] objectForKey:CDArrayElementTypeKey]);
}

/* An attribute of the element type, standing for one element of an array
   wherever a comparison wants an attribute to say how its values are
   compared and bound. */
static NSAttributeDescription *elementAttribute(NSAttributeType type){
   static NSMutableDictionary *attributes=nil;

   @synchronized([NSAttributeDescription class]){
    if(attributes==nil)
     attributes=[[NSMutableDictionary alloc] init];

    NSNumber               *key=[NSNumber numberWithUnsignedInteger:type];
    NSAttributeDescription *attribute=[attributes objectForKey:key];

    if(attribute==nil){
     attribute=[[[NSAttributeDescription alloc] init] autorelease];
     [attribute setName:@"element"];
     [attribute setAttributeType:type];
     [attributes setObject:attribute forKey:key];
    }
    return attribute;
   }
}

static void appendJSONString(NSMutableString *json,NSString *string){
   NSUInteger i,length=[string length];

   [json appendString:@"\""];
   for(i=0;i<length;i++){
    unichar c=[string characterAtIndex:i];

    if(c=='"' || c=='\\')
     [json appendFormat:@"\\%C",c];
    else if(c<0x20)
     [json appendFormat:@"\\u%04x",(unsigned)c];
    else
     [json appendFormat:@"%C",c];
   }
   [json appendString:@"\""];
}

/* A number as JSON has it, or as a string where JSON has no number for it:
   NaN and the infinities are kept so, as text. */
static void appendJSONDouble(NSMutableString *json,double value){
   if(isnan(value))
    [json appendString:@"\"NaN\""];
   else if(isinf(value))
    [json appendString:(value>0)?@"\"Infinity\"":@"\"-Infinity\""];
   else
    [json appendFormat:@"%.17g",value];
}

/* The JSON an array of elements of the given type is kept as, or nil for a
   value that is not such an array.  Each element is written as a column of
   its type holds it - a date as its reference-date interval, a UUID as its
   uppercase string - and a decimal as a string, so that no database reads
   it as a double on the way in. */
static NSString *JSONFromArrayValue(id value,NSAttributeType type){
   if([value isKindOfClass:[NSOrderedSet class]])
    value=[(NSOrderedSet *)value array];
   if(![value isKindOfClass:[NSArray class]])
    return nil;

   NSMutableString *json=[NSMutableString stringWithString:@"["];
   BOOL             first=YES;

   for(id element in (NSArray *)value){
    if(!first)
     [json appendString:@","];
    first=NO;

    if(element==[NSNull null]){
     [json appendString:@"null"];
     continue;
    }

    switch(type){
     case NSStringAttributeType:
      if(![element isKindOfClass:[NSString class]])
       return nil;
      appendJSONString(json,element);
      break;
     case NSInteger16AttributeType:
     case NSInteger32AttributeType:
     case NSInteger64AttributeType:
      if(![element isKindOfClass:[NSNumber class]])
       return nil;
      [json appendFormat:@"%lld",[element longLongValue]];
      break;
     case NSDoubleAttributeType:
     case NSFloatAttributeType:
      if(![element isKindOfClass:[NSNumber class]])
       return nil;
      appendJSONDouble(json,[element doubleValue]);
      break;
     case NSDecimalAttributeType:
      if(![element isKindOfClass:[NSNumber class]])
       return nil;
      appendJSONString(json,[element description]);
      break;
     case NSBooleanAttributeType:
      if(![element isKindOfClass:[NSNumber class]])
       return nil;
      [json appendString:[element boolValue]?@"true":@"false"];
      break;
     case NSDateAttributeType:
      if(![element isKindOfClass:[NSDate class]])
       return nil;
      appendJSONDouble(json,[element timeIntervalSinceReferenceDate]);
      break;
     case NSUUIDAttributeType:
      if(![element isKindOfClass:[NSUUID class]])
       return nil;
      appendJSONString(json,[(NSUUID *)element UUIDString]);
      break;
     default:
      return nil;
    }
   }
   [json appendString:@"]"];

   return json;
}

static NSUInteger skipJSONSpace(NSString *json,NSUInteger at){
   NSUInteger length=[json length];

   while(at<length){
    unichar c=[json characterAtIndex:at];

    if(c!=' ' && c!='\t' && c!='\n' && c!='\r')
     break;
    at++;
   }
   return at;
}

/* One value of a flat JSON array: a string, a number, true, false or null.
   Answers the string's text or the other's token, *kind saying which ('s'
   for a string, 'n' for a number, 't', 'f', or '0' for null), or nil on
   JSON that is not such a value. */
static NSString *nextJSONValue(NSString *json,NSUInteger *at,unichar *kind){
   NSUInteger length=[json length],i=skipJSONSpace(json,*at);

   if(i>=length)
    return nil;

   unichar c=[json characterAtIndex:i];

   if(c=='"'){
    NSMutableString *text=[NSMutableString string];

    for(i++;i<length;i++){
     c=[json characterAtIndex:i];
     if(c=='"'){
      *at=i+1;
      *kind='s';
      return text;
     }
     if(c!='\\'){
      [text appendFormat:@"%C",c];
      continue;
     }
     if(++i>=length)
      return nil;
     c=[json characterAtIndex:i];
     switch(c){
      case 'b': [text appendString:@"\b"]; break;
      case 'f': [text appendString:@"\f"]; break;
      case 'n': [text appendString:@"\n"]; break;
      case 'r': [text appendString:@"\r"]; break;
      case 't': [text appendString:@"\t"]; break;
      case 'u': {
       unsigned code=0;

       if(i+4>=length || ![[NSScanner scannerWithString:[json substringWithRange:NSMakeRange(i+1,4)]] scanHexInt:&code])
        return nil;
       [text appendFormat:@"%C",(unichar)code];
       i+=4;
       break;
      }
      default:
       [text appendFormat:@"%C",c];
       break;
     }
    }
    return nil;
   }

   NSUInteger start=i;

   while(i<length){
    c=[json characterAtIndex:i];
    if(c==',' || c==']' || c==' ' || c=='\t' || c=='\n' || c=='\r')
     break;
    i++;
   }
   if(i==start)
    return nil;

   NSString *token=[json substringWithRange:NSMakeRange(start,i-start)];

   *at=i;
   if([token isEqualToString:@"true"])
    *kind='t';
   else if([token isEqualToString:@"false"])
    *kind='f';
   else if([token isEqualToString:@"null"])
    *kind='0';
   else
    *kind='n';
   return token;
}

static id arrayElementFromJSON(NSString *text,unichar kind,NSAttributeType type){
   if(kind=='0')
    return [NSNull null];

   switch(type){
    case NSStringAttributeType:
     return text;
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
     if(kind=='t' || kind=='f')
      return [NSNumber numberWithLongLong:(kind=='t')];
     return [NSNumber numberWithLongLong:strtoll([text UTF8String],NULL,10)];
    case NSDoubleAttributeType:
    case NSFloatAttributeType:
    case NSDateAttributeType: {
     double value;

     if([text isEqualToString:@"NaN"])
      value=NAN;
     else if([text isEqualToString:@"Infinity"])
      value=INFINITY;
     else if([text isEqualToString:@"-Infinity"])
      value=-INFINITY;
     else
      value=strtod([text UTF8String],NULL);

     if(type==NSDateAttributeType)
      return [NSDate dateWithTimeIntervalSinceReferenceDate:value];
     return (type==NSFloatAttributeType)?[NSNumber numberWithFloat:(float)value]:[NSNumber numberWithDouble:value];
    }
    case NSDecimalAttributeType:
     return [NSDecimalNumber decimalNumberWithString:text];
    case NSBooleanAttributeType:
     if(kind=='t' || kind=='f')
      return [NSNumber numberWithBool:(kind=='t')];
     return [NSNumber numberWithBool:([text doubleValue]!=0)];
    case NSUUIDAttributeType: {
     NSUUID *uuid=[[[NSUUID alloc] initWithUUIDString:text] autorelease];

     return (uuid!=nil)?(id)uuid:(id)[NSNull null];
    }
    default:
     return text;
   }
}

/* The array the JSON of an array attribute holds, its elements of the
   given type; nil for JSON that is not a flat array. */
static NSArray *arrayValueFromJSON(NSString *json,NSAttributeType type){
   NSUInteger      length=[json length],at=skipJSONSpace(json,0);
   NSMutableArray *result=[NSMutableArray array];

   if(at>=length || [json characterAtIndex:at]!='[')
    return nil;
   at=skipJSONSpace(json,at+1);
   if(at<length && [json characterAtIndex:at]==']')
    return [NSArray array];

   for(;;){
    unichar   kind=0;
    NSString *text=nextJSONValue(json,&at,&kind);

    if(text==nil)
     return nil;
    [result addObject:arrayElementFromJSON(text,kind,type)];

    at=skipJSONSpace(json,at);
    if(at>=length)
     return nil;
    if([json characterAtIndex:at]==']')
     return [NSArray arrayWithArray:result];
    if([json characterAtIndex:at]!=',')
     return nil;
    at++;
   }
}

/* ------------------------------------------------------------------ */
#pragma mark - Values to and from text parameters
/* ------------------------------------------------------------------ */

/* Binary values travel to the driver as themselves; each driver writes the
   literal its database expects. */
static id parameterFromData(NSData *data){
   return data;
}

/* The text parameter for value, or nil when the column should be NULL. */
static id textParameterForAttribute(NSAttributeDescription *attribute,id value){
   if(value==nil || value==[NSNull null])
    return nil;

   /* An array of values is its JSON. */
   NSAttributeType elementType=arrayElementType(attribute);

   if(elementType!=NSUndefinedAttributeType){
    NSString *json=JSONFromArrayValue(value,elementType);

    if(json==nil)
     NSLog(@"The value of %@ is not an array of %@ values: %@",[attribute name],[[attribute userInfo] objectForKey:CDArrayElementTypeKey],value);
    return json;
   }

   switch([attribute attributeType]){
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
     return [NSString stringWithFormat:@"%lld",[value longLongValue]];
    case NSBooleanAttributeType:
     return [value boolValue]?@"1":@"0";   /* PostgreSQL and MySQL both read these */
    case NSDoubleAttributeType:
    case NSFloatAttributeType:
     return [NSString stringWithFormat:@"%.17g",[value doubleValue]];
    case NSDecimalAttributeType:
     return [value description];
    case NSDateAttributeType:
     /* Stored as the reference-date interval, like the SQLite store: the
        round trip is exact and ordering is the natural numeric one. */
     return [NSString stringWithFormat:@"%.17g",[value timeIntervalSinceReferenceDate]];
    case NSBinaryDataAttributeType:
     return parameterFromData(value);
    case NSStringAttributeType:
     return [value description];
    case NSUUIDAttributeType:
     return [(NSUUID *)value UUIDString];
    case NSURIAttributeType:
     return [(NSURL *)value absoluteString];
    case NSTransformableAttributeType:
    default: {
     NSData *data=dataFromTransformableValue(attribute,value);

     return (data!=nil)?parameterFromData(data):nil;
    }
   }
}

static id attributeValueFromResult(id<CDSQLResult> result,int row,int column,NSAttributeDescription *attribute){
   if([result isNullAtRow:row column:column])
    return nil;

   NSAttributeType elementType=arrayElementType(attribute);

   if(elementType!=NSUndefinedAttributeType)
    return arrayValueFromJSON([result stringAtRow:row column:column],elementType);

   switch([attribute attributeType]){
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
     return [NSNumber numberWithLongLong:[result longLongAtRow:row column:column]];
    case NSBooleanAttributeType: {
     /* PostgreSQL answers t/f, MySQL 1/0; both are written as 1/0. */
     NSString *text=[result stringAtRow:row column:column];
     unichar   first=([text length]>0)?[text characterAtIndex:0]:'0';

     return [NSNumber numberWithBool:(first=='t' || first=='T' || first=='1' || first=='y' || first=='Y')];
    }
    case NSDoubleAttributeType:
     return [NSNumber numberWithDouble:[result doubleAtRow:row column:column]];
    case NSFloatAttributeType:
     return [NSNumber numberWithFloat:(float)[result doubleAtRow:row column:column]];
    case NSDecimalAttributeType:
     return [NSDecimalNumber decimalNumberWithString:[result stringAtRow:row column:column]];
    case NSDateAttributeType:
     return [NSDate dateWithTimeIntervalSinceReferenceDate:[result doubleAtRow:row column:column]];
    case NSBinaryDataAttributeType:
     return [result dataAtRow:row column:column];
    case NSStringAttributeType:
     return [result stringAtRow:row column:column];
    case NSUUIDAttributeType:
     return [[[NSUUID alloc] initWithUUIDString:[result stringAtRow:row column:column]] autorelease];
    case NSURIAttributeType:
     return [NSURL URLWithString:[result stringAtRow:row column:column]];
    case NSTransformableAttributeType:
    default:
     return transformableValueFromData(attribute,[result dataAtRow:row column:column]);
   }
}


/* Attribute types whose stored representation compares exactly like the
   in-memory value.  Unlike the SQLite store, numeric and uuid columns keep
   their own types here, so decimals compare exactly too; binary and
   transformable values remain non-canonical blobs and are filtered in
   memory.  A UUID orders as -[NSUUID compare:] does, by its bytes:
   PostgreSQL's uuid type compares them, and MySQL's char(36) holds them
   as uppercase hex, whose digits and letters every collation orders as
   their bytes do. */
static BOOL attributeComparesExactlyInSQL(NSAttributeDescription *attribute){
   switch([attribute attributeType]){
    case NSUUIDAttributeType:
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
    case NSBooleanAttributeType:
    case NSDoubleAttributeType:
    case NSFloatAttributeType:
    case NSDecimalAttributeType:
    case NSDateAttributeType:
    case NSStringAttributeType:
     return YES;
    default:
     return NO;
   }
}

/* Types whose stored form compares EQUAL exactly, which is a wider set than
   the one that ORDERS exactly: bytes are stored as themselves, so = and IN
   are exact for them even though < and > would mean nothing.
 
   Transformable values are not here: what is stored is whatever the value
   transformer produced, and two equal objects need not archive to the same
   bytes. */
static BOOL attributeEqualityIsExactInSQL(NSAttributeDescription *attribute){
   switch([attribute attributeType]){
    case NSUUIDAttributeType:
    case NSBinaryDataAttributeType:
     return YES;
    default:
     return attributeComparesExactlyInSQL(attribute);
   }
}

/* A stable 64-bit key for the advisory locks that serialize creating a
   store, derived from the schema it lives in (FNV-1a).  Two processes
   opening the same brand-new store race to create it otherwise: SQLite
   hides that behind its file lock, a server does not. */
static long long advisoryLockKeyForSchema(NSString *schema){
   const char        *bytes=[(schema!=nil)?schema:@"public" UTF8String];
   unsigned long long hash=14695981039346656037ULL;

   while(*bytes!='\0'){
    hash^=(unsigned char)*bytes++;
    hash*=1099511628211ULL;
   }

   return (long long)hash;
}

/* ------------------------------------------------------------------ */
#pragma mark - Store metadata
/* ------------------------------------------------------------------ */

@implementation CDSQLStore (CDSQLMetadata)

-(NSDictionary *)_readMetadataWithError:(NSError **)error {
   if(![self tableExists:@"Z_METADATA"]){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreInvalidTypeError userInfo:[NSDictionary dictionaryWithObject:@"The database does not hold a CoreData store (missing Z_METADATA)" forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   id<CDSQLResult> result=[self execute:@"SELECT \"Z_UUID\", \"Z_PLIST\" FROM \"Z_METADATA\" LIMIT 1" parameters:nil error:error];

   if(result==nil)
    return nil;

   NSMutableDictionary *metadata=[NSMutableDictionary dictionary];

   if((int)[result rowCount]>0){
    if(![result isNullAtRow:0 column:1]){
     NSData       *plistData=[result dataAtRow:0 column:1];
     NSDictionary *plist=(plistData!=nil)?[NSPropertyListSerialization propertyListWithData:plistData options:NSPropertyListImmutable format:NULL error:NULL]:nil;

     if([plist isKindOfClass:[NSDictionary class]])
      [metadata addEntriesFromDictionary:plist];
    }

    if(![result isNullAtRow:0 column:0])
     [metadata setObject:[result stringAtRow:0 column:0] forKey:NSStoreUUIDKey];
   }

   
   [metadata setObject:[self type] forKey:NSStoreTypeKey];

   return metadata;
}

-(BOOL)_writeMetadata:(NSDictionary *)metadata error:(NSError **)error {
   NSMutableDictionary *plist=[NSMutableDictionary dictionaryWithDictionary:metadata];

   [plist removeObjectForKey:NSStoreUUIDKey];
   [plist removeObjectForKey:NSStoreTypeKey];

   NSData *plistData=[NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];

   if(plistData==nil)
    return NO;

   NSString *uuid=[metadata objectForKey:NSStoreUUIDKey];
   NSArray  *parameters=[NSArray arrayWithObjects:
                            [NSString stringWithFormat:@"%d",CDSQLStoreMetadataVersion],
                            (uuid!=nil)?(id)uuid:(id)[NSNull null],
                            parameterFromData(plistData),
                            nil];

   NSString *sql=[NSString stringWithFormat:@"INSERT INTO \"Z_METADATA\" (\"Z_VERSION\", \"Z_UUID\", \"Z_PLIST\") VALUES ($1, $2, $3)%@",
                                            [self upsertClauseForColumns:[NSArray arrayWithObjects:@"\"Z_UUID\"",@"\"Z_PLIST\"",nil]
                                                              keyColumns:[NSArray arrayWithObject:@"\"Z_VERSION\""]]];

   return [self command:sql parameters:parameters error:error];
}

@end

/* ------------------------------------------------------------------ */
#pragma mark - Persistent history: what this needs from the framework
/* ------------------------------------------------------------------ */

/* Everything else in this store is written against public API, so that the
   same source builds against Apple's CoreData and can be arbitrated there.
   Persistent history is the one feature that cannot be: nothing public says
   whether a history request is a fetch or a purge, nor what it is anchored
   to.  Apple publishes `token`, `fetchRequest` and `resultType` and no more,
   the two kinds of request are the same class with the same requestType, and
   the framework here keeps the same three answers to itself.

   FreeCoreData answers both halves of that publicly, as additions of its
   own: -isPurgeRequest, -anchorDate and -anchorTransactionNumber for reading
   a request, and factory methods on the transaction, change and token
   classes for building what a store hands back.  Nothing here reaches into
   the framework.
 
   The declarations are repeated here rather than imported so that this file
   still compiles against Apple's CoreData, which has none of them; every
   call is guarded by historySupportedByFramework(), which is false there,
   and history requests are then reported as unsupported.

   The store side of the arrangement needs nothing special: the coordinator
   asks each store for its history position by respondsToSelector:, so
   implementing -_historyTrackingEnabled and -_lastHistoryTransactionNumber
   is all it takes to join in. */

/* Reading the request: public API in FreeCoreData, absent from Apple's, so
   it is declared here to compile against either. */
@interface NSPersistentHistoryChangeRequest (CDFreeCoreDataAPI)
-(BOOL)isPurgeRequest;
-(NSDate *)anchorDate;
-(int64_t)anchorTransactionNumber;
@end

@interface NSPersistentHistoryToken (CDFreeCoreDataAPI)
+(instancetype)tokenWithTransactionNumbersByStoreIdentifier:(NSDictionary *)numbers;
-(int64_t)transactionNumberForStoreIdentifier:(NSString *)identifier;
@end

@interface NSPersistentHistoryTransaction (CDFreeCoreDataAPI)
+(instancetype)transactionWithNumber:(int64_t)number
                           timestamp:(NSDate *)timestamp
                              author:(NSString *)author
                         contextName:(NSString *)contextName
                           processID:(NSString *)processID
                            bundleID:(NSString *)bundleID
                     storeIdentifier:(NSString *)storeIdentifier
                             changes:(NSArray *)changes;
@end

@interface NSPersistentHistoryChange (CDFreeCoreDataAPI)
+(instancetype)changeWithID:(int64_t)changeID
                       type:(NSPersistentHistoryChangeType)type
                   objectID:(NSManagedObjectID *)objectID
          updatedProperties:(NSSet *)updatedProperties
                  tombstone:(NSDictionary *)tombstone;
@end

/* Whether the CoreData this store is running against publishes what a store
   needs to implement history: FreeCoreData yes, Apple's no. */
static BOOL historySupportedByFramework(void){
   static BOOL checked=NO;
   static BOOL available=NO;

   if(!checked){
    available=[NSPersistentHistoryChangeRequest instancesRespondToSelector:@selector(isPurgeRequest)] &&
              [NSPersistentHistoryTransaction respondsToSelector:@selector(transactionWithNumber:timestamp:author:contextName:processID:bundleID:storeIdentifier:changes:)] &&
              [NSPersistentHistoryChange respondsToSelector:@selector(changeWithID:type:objectID:updatedProperties:tombstone:)] &&
              [NSPersistentHistoryToken respondsToSelector:@selector(tokenWithTransactionNumbersByStoreIdentifier:)];
    checked=YES;
   }

   return available;
}

/* ------------------------------------------------------------------ */
#pragma mark - External binary data
/* ------------------------------------------------------------------ */

/* Where a store keeps the values it keeps outside its rows: FreeCoreData's
   CDExternalDataStore, given with CDExternalDataStoreOption.  Declared
   here, as the history additions are, when building against Apple's
   framework, which has neither; there no store is ever given one. */
#if !__has_include(<CoreData/CDExternalDataStore.h>)
@protocol CDExternalDataStore <NSObject>
- (BOOL)writeData:(NSData *)data named:(NSString *)name error:(NSError **)error;
- (NSData *)dataNamed:(NSString *)name;
- (BOOL)removeDataNamed:(NSString *)name error:(NSError **)error;
@optional
- (BOOL)removeAllDataWithError:(NSError **)error;
- (BOOL)copyDataNamed:(NSString *)name toName:(NSString *)newName error:(NSError **)error;
@end
#endif

/* A value an external data store gave that says where it is kept
   (FreeCoreData's CDExternalDataReference, asked for by selector): given
   to another row, it is copied there rather than read and written
   again. */
@interface NSData (CDExternalDataReference)
-(id)externalDataStore;
-(NSString *)externalDataName;
@end

/* A Binary Data attribute that allows external storage keeps every value
   with a byte in front, as the SQLite store does (Apple's format): 1 and
   the bytes, or - for a value larger than 128 KiB, when the store has an
   external data store - 2 and the name it is kept under, ending in a NUL.
   Without one every value is kept in its row. */
enum {
   CDExternalMarkerInline=1,
   CDExternalMarkerReference=2,
   CDExternalDataThreshold=131072,
};

/* Which columns hold values in the external format ("TABLE.COLUMN"), as
   the store's metadata records them - FreeCoreData's own key, as Apple's
   stores keep keys of their own there. */
static NSString * const CDSQLExternalColumnsKey=@"CDSQLExternalStorageColumns";

/* Which columns hold arrays of values as JSON, and of which element type
   ("TABLE.COLUMN" -> "String"): what a column holds when the model no
   longer says, so that it can be read back into an archive. */
static NSString * const CDSQLArrayColumnsKey=@"CDSQLArrayColumns";

static BOOL attributeStoresExternally(NSPropertyDescription *property){
   return [property isKindOfClass:[NSAttributeDescription class]] &&
          [(NSAttributeDescription *)property attributeType]==NSBinaryDataAttributeType &&
          [(NSAttributeDescription *)property allowsExternalBinaryDataStorage];
}

/* The name stored bytes hold, or nil when they hold none. */
static NSString *externalReferenceName(NSData *stored){
   const uint8_t *bytes=[stored bytes];
   NSUInteger     length=[stored length],end=1;

   if(length<2 || bytes[0]!=CDExternalMarkerReference)
    return nil;
   while(end<length && bytes[end]!=0)
    end++;
   return [[[NSString alloc] initWithBytes:bytes+1 length:end-1 encoding:NSASCIIStringEncoding] autorelease];
}

/* ------------------------------------------------------------------ */
#pragma mark - Batch results
/* ------------------------------------------------------------------ */

/* The framework builds these with an initializer of its own, which is
   private.  Nothing stops a store outside the framework from producing one
   the public way: the classes declare no designated initializer, do not mark
   -init unavailable, and expose -result/-resultType as readonly properties,
   so a subclass that carries its own values and answers those two messages
   is a perfectly ordinary NSBatchUpdateResult.  The persistent store
   coordinator hands whatever the store returns straight back to the caller,
   on this framework and on Apple's alike. */

@interface CDBatchInsertResult : NSBatchInsertResult {
   id _value;
   NSBatchInsertRequestResultType _type;
}
-(instancetype)initWithValue:(id)value type:(NSBatchInsertRequestResultType)type;
@end

@implementation CDBatchInsertResult

-(instancetype)initWithValue:(id)value type:(NSBatchInsertRequestResultType)type {
   if((self=[super init])==nil)
    return nil;
   _value=[value retain];
   _type=type;
   return self;
}

-(void)dealloc { [_value release]; [super dealloc]; }
-(id)result { return _value; }
-(NSBatchInsertRequestResultType)resultType { return _type; }

@end

@interface CDBatchUpdateResult : NSBatchUpdateResult {
   id _value;
   NSBatchUpdateRequestResultType _type;
}
-(instancetype)initWithValue:(id)value type:(NSBatchUpdateRequestResultType)type;
@end

@implementation CDBatchUpdateResult

-(instancetype)initWithValue:(id)value type:(NSBatchUpdateRequestResultType)type {
   if((self=[super init])==nil)
    return nil;
   _value=[value retain];
   _type=type;
   return self;
}

-(void)dealloc { [_value release]; [super dealloc]; }
-(id)result { return _value; }
-(NSBatchUpdateRequestResultType)resultType { return _type; }

@end

@interface CDBatchDeleteResult : NSBatchDeleteResult {
   id _value;
   NSBatchDeleteRequestResultType _type;
}
-(instancetype)initWithValue:(id)value type:(NSBatchDeleteRequestResultType)type;
@end

@implementation CDBatchDeleteResult

-(instancetype)initWithValue:(id)value type:(NSBatchDeleteRequestResultType)type {
   if((self=[super init])==nil)
    return nil;
   _value=[value retain];
   _type=type;
   return self;
}

-(void)dealloc { [_value release]; [super dealloc]; }
-(id)result { return _value; }
-(NSBatchDeleteRequestResultType)resultType { return _type; }

@end

@interface CDPersistentHistoryResult : NSPersistentHistoryResult {
   id _value;
   NSPersistentHistoryResultType _type;
}
-(instancetype)initWithValue:(id)value type:(NSPersistentHistoryResultType)type;
@end

@implementation CDPersistentHistoryResult

-(instancetype)initWithValue:(id)value type:(NSPersistentHistoryResultType)type {
   if((self=[super init])==nil)
    return nil;
   _value=[value retain];
   _type=type;
   return self;
}

-(void)dealloc { [_value release]; [super dealloc]; }
-(id)result { return _value; }
-(NSPersistentHistoryResultType)resultType { return _type; }

@end

@implementation CDSQLStore

/* ------------------------------------------------------------------ */
#pragma mark - Lifecycle
/* ------------------------------------------------------------------ */

-initWithPersistentStoreCoordinator:(NSPersistentStoreCoordinator *)root configurationName:(NSString *)name URL:(NSURL *)url options:(NSDictionary *)options {
   if((self=[super initWithPersistentStoreCoordinator:root configurationName:name URL:url options:options])==nil)
    return nil;

   _schemaName=[[options objectForKey:CDSQLStoreSchemaNameOption] copy];
   _entityIDs=[[NSMutableDictionary alloc] init];
   _entityNamesByID=[[NSMutableDictionary alloc] init];
   _rowVersions=[[NSMutableDictionary alloc] init];

   return self;
}

-(void)dealloc {
   [self closeConnection];
   [_schemaName release];
   [_entityIDs release];
   [_entityNamesByID release];
   [_entityIDLists release];
   [_rowVersions release];
   [_rowSQL release];
   [_externalDataStore release];
   [_externalDataWritten release];
   [_externalDataReleased release];
   [super dealloc];
}

/* Sugar for the migration code, which issues a lot of one-off DDL. */
-(BOOL)_command:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
   return [self command:sql parameters:parameters error:error];
}

-(BOOL)isInTransaction {
   return _inTransaction;
}

-(void)setInTransaction:(BOOL)flag {
   _inTransaction=flag;
}

/* The class-side entry points need a connection but have no store: they
   open one of their own, which is also how they reach the driver and the
   dialect a subclass supplies. */
+(instancetype)_temporaryStoreForURL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error {
   CDSQLStore *store=[[[self alloc] initWithPersistentStoreCoordinator:nil configurationName:nil URL:url options:options] autorelease];

   if(![store openConnectionWithURL:url options:options error:error])
    return nil;

   return store;
}

/* A URL names a database here, not a store: which store inside it is in
   the options, as CDSQLStoreSchemaNameOption.  So these take them, and the
   pair without them - all Apple's coordinator can call - reads and writes
   whatever the connection's default schema holds, which is the best it can
   do with the address it was given. */
+(NSDictionary *)metadataForPersistentStoreWithURL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error {
   CDSQLStore *store=[self _temporaryStoreForURL:url options:options error:error];

   if(store==nil)
    return nil;

   NSDictionary *metadata=[store _readMetadataWithError:error];

   [store closeConnection];

   return metadata;
}

+(BOOL)setMetadata:(NSDictionary *)metadata forPersistentStoreWithURL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error {
   CDSQLStore *store=[self _temporaryStoreForURL:url options:options error:error];

   if(store==nil)
    return NO;

   BOOL result=[store _writeMetadata:metadata error:error];

   [store closeConnection];

   return result;
}

+(NSDictionary *)metadataForPersistentStoreWithURL:(NSURL *)url error:(NSError **)error {
   return [self metadataForPersistentStoreWithURL:url options:nil error:error];
}

+(BOOL)setMetadata:(NSDictionary *)metadata forPersistentStoreWithURL:(NSURL *)url error:(NSError **)error {
   return [self setMetadata:metadata forPersistentStoreWithURL:url options:nil error:error];
}

-(void)setMetadata:(NSDictionary *)value {
   [super setMetadata:value];

   /* Persist metadata changes immediately, so version stamps survive
      without an explicit save. */
   if([self tableExists:@"Z_METADATA"])
    [self _writeMetadata:[self metadata] error:NULL];
}

+(BOOL)destroyStoreAtURL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error {
   CDSQLStore *store=[self _temporaryStoreForURL:url options:options error:error];

   if(store==nil)
    return NO;

   BOOL result=[store _destroyContentsWithError:error];

   [store closeConnection];

   return result;
}

/* Everything this store owns: the whole schema when it has one of its own
   (which is the subclass's business, since a "schema" is a database in some
   databases), otherwise the tables it created. */
-(BOOL)_destroyContentsWithError:(NSError **)error {
   if([self schemaName]!=nil)
    return [self dropSchemaWithError:error];

   id<CDSQLResult> tables=[self execute:[self tablesInSchemaSQL] parameters:nil error:error];

   if(tables==nil)
    return NO;

   NSUInteger i,count=[tables rowCount];

   for(i=0;i<count;i++){
    NSString *name=[tables stringAtRow:i column:0];

    if(![name hasPrefix:@"Z"])
     continue;
    if(![self command:[self dropTableSQLForTable:name] parameters:nil error:error])
     return NO;
   }

   return YES;
}

/* ------------------------------------------------------------------ */
#pragma mark - Entity/schema bookkeeping
/* ------------------------------------------------------------------ */

-(NSArray *)_storeEntities {
   NSManagedObjectModel *model=[[self persistentStoreCoordinator] managedObjectModel];

   if([self configurationName]==nil)
    return [model entities];

   return [model entitiesForConfiguration:[self configurationName]];
}

-(void)_registerEntityID:(long long)entityID forName:(NSString *)name {
   NSNumber *number=[NSNumber numberWithLongLong:entityID];

   [_entityIDs setObject:number forKey:name];
   [_entityNamesByID setObject:name forKey:number];
   [_entityIDLists removeAllObjects];
}

/* The condition that a row of entity's root table is entity's own, or one
   of its subentities' - "alias"."Z_ENT" IN (3, 4) - or nil for a root
   entity, whose table holds no other entity's rows.  Siblings sharing a
   table may each declare a relationship of one name, and so share its
   foreign-key column: a foreign key's rows are a destination's only when
   they are of the destination's entities.  An entity with no Z_ENT yet has
   no rows to tell apart, and gets nil rather than an IN (0) matching none. */
-(NSString *)_onlyRowsOfEntity:(NSEntityDescription *)entity column:(NSString *)entityColumn {
   if(rootEntity(entity)==entity || [_entityIDs objectForKey:[entity name]]==nil)
    return nil;

   NSString *list=[_entityIDLists objectForKey:[entity name]];

   if(list==nil){
    NSMutableArray *entityIDs=[NSMutableArray array];

    [self _collectEntityIDsOfEntity:entity into:entityIDs];
    list=[entityIDs componentsJoinedByString:@", "];
    if(_entityIDLists==nil)
     _entityIDLists=[[NSMutableDictionary alloc] init];
    [_entityIDLists setObject:list forKey:[entity name]];
   }
   return [NSString stringWithFormat:@"%@ IN (%@)",entityColumn,list];
}

/* " AND " and that condition, or "" when there is none. */
-(NSString *)_andOnlyRowsOfEntity:(NSEntityDescription *)entity column:(NSString *)entityColumn {
   NSString *condition=[self _onlyRowsOfEntity:entity column:entityColumn];

   return (condition==nil)?@"":[@" AND " stringByAppendingString:condition];
}

-(long long)_entityIDForEntity:(NSEntityDescription *)entity {
   return [[_entityIDs objectForKey:[entity name]] longLongValue];
}

-(NSEntityDescription *)_entityForEntityID:(long long)entityID {
   NSManagedObjectModel *model=[[self persistentStoreCoordinator] managedObjectModel];
   NSString             *name=[_entityNamesByID objectForKey:[NSNumber numberWithLongLong:entityID]];

   if(name==nil)
    return nil;

   return [[model entitiesByName] objectForKey:name];
}

-(void)_collectEntityIDsOfEntity:(NSEntityDescription *)entity into:(NSMutableArray *)result {
   [result addObject:[NSNumber numberWithLongLong:[self _entityIDForEntity:entity]]];

   for(NSEntityDescription *subentity in [entity subentities])
    [self _collectEntityIDsOfEntity:subentity into:result];
}

/* The side of a many-to-many (or inverse-less to-many) relationship that
   names its join table: the one whose owner has the smaller entity ID,
   ties broken by relationship name.  Schema code takes the join from this
   side, so the table's columns, key and index don't depend on the order
   a dictionary gives the relationships in. */
-(NSRelationshipDescription *)_canonicalJoinRelationship:(NSRelationshipDescription *)relationship {
   NSRelationshipDescription *inverse=[relationship inverseRelationship];
   long long                  ownerID,destinationID;

   if(inverse==nil || ![inverse isToMany])
    return relationship;
   ownerID=[self _entityIDForEntity:[relationship entity]];
   destinationID=[self _entityIDForEntity:[relationship destinationEntity]];
   if(ownerID!=destinationID)
    return (ownerID<destinationID)?relationship:inverse;
   return ([[relationship name] compare:[inverse name]]!=NSOrderedDescending)?relationship:inverse;
}

/* The join table of a many-to-many (or inverse-less to-many) relationship,
   from the point of view of its owner.  Both sides of a many-to-many share
   one table; the canonical side is the one with the smaller entity ID (ties
   broken by relationship name). */
-(NSDictionary *)_joinSpecForRelationship:(NSRelationshipDescription *)relationship {
   NSRelationshipDescription *inverse=[relationship inverseRelationship];
   NSEntityDescription       *owner=[relationship entity];
   NSEntityDescription       *destination=[relationship destinationEntity];
   long long                  ownerID=[self _entityIDForEntity:owner];
   long long                  destinationID=[self _entityIDForEntity:destination];
   NSRelationshipDescription *canonicalRelationship=[self _canonicalJoinRelationship:relationship];
   BOOL                       canonical=(canonicalRelationship==relationship);

   long long                  canonicalOwnerID=canonical?ownerID:destinationID;

   NSString *table=[NSString stringWithFormat:@"Z_%lld%@",canonicalOwnerID,[[canonicalRelationship name] uppercaseString]];
   NSString *ownerColumn,*destinationColumn;

   if(inverse!=nil)
    ownerColumn=[NSString stringWithFormat:@"Z_%lld%@",ownerID,[[inverse name] uppercaseString]];
   else
    ownerColumn=[NSString stringWithFormat:@"Z_%lld%@",ownerID,[[owner name] uppercaseString]];

   destinationColumn=[NSString stringWithFormat:@"Z_%lld%@",destinationID,[[relationship name] uppercaseString]];

   /* Both names just came out the same, the entity and the relationship
      being the same on both sides of a reflexive relationship.  The
      second column is REFLEXIVE, as it is on Apple, so a row still names
      an owner and a member. */
   if(relationshipIsReflexive(relationship))
    destinationColumn=@"REFLEXIVE";

   return [NSDictionary dictionaryWithObjectsAndKeys:table,@"table",ownerColumn,@"ownerColumn",destinationColumn,@"destinationColumn",nil];
}

/* ------------------------------------------------------------------ */
#pragma mark - Schema creation and loading
/* ------------------------------------------------------------------ */

/* The columns a root entity's table holds, as {name, type, generatedFrom},
   in the order they are created.  Schema creation and schema migration both
   read the layout from here, so the two cannot drift apart. */
-(NSArray *)_columnSpecsForRootEntity:(NSEntityDescription *)entity amongEntities:(NSArray *)storeEntities {
   NSMutableArray      *specs=[NSMutableArray array];

   [specs addObject:[NSDictionary dictionaryWithObjectsAndKeys:@"Z_PK",@"name",[self _bigIntegerType],@"type",nil]];
   [specs addObject:[NSDictionary dictionaryWithObjectsAndKeys:@"Z_ENT",@"name",[self _integerType],@"type",nil]];
   [specs addObject:[NSDictionary dictionaryWithObjectsAndKeys:@"Z_OPT",@"name",[self _integerType],@"type",nil]];

   for(NSArray *entry in [columnsOfTable(entity) objectForKey:@"list"]){
    NSString              *column=[entry objectAtIndex:0];
    NSPropertyDescription *property=[entry objectAtIndex:1];

    if([property isKindOfClass:[NSAttributeDescription class]]){
     NSAttributeDescription *attribute=(NSAttributeDescription *)property;
     NSString               *source=generatedColumnSourceName(attribute,entity);
     NSMutableDictionary    *spec=[NSMutableDictionary dictionaryWithObjectsAndKeys:
                                      column,@"name",
                                      [self _columnTypeForAttribute:attribute],@"type",
                                      nil];

     if(source!=nil)
      [spec setObject:columnOf([property entity],source) forKey:@"generatedFrom"];
     [specs addObject:spec];
    }
    else
     [specs addObject:[NSDictionary dictionaryWithObjectsAndKeys:column,@"name",[self _bigIntegerType],@"type",nil]];
   }

   /* An ordered foreign-key to-many keeps its order in a hidden Z_FOK_
      column on the destination (many-side) table. */
   for(NSEntityDescription *other in storeEntities)
    for(NSRelationshipDescription *incoming in [[other relationshipsByName] allValues])
     if([incoming isToMany] && [incoming isOrdered] &&
        !relationshipUsesJoinTable(incoming) &&
        rootEntity([incoming destinationEntity])==entity)
      [specs addObject:[NSDictionary dictionaryWithObjectsAndKeys:foreignKeyOrderColumn(incoming),@"name",[self _bigIntegerType],@"type",nil]];

   return specs;
}

/* The DDL type of an attribute's column: its type's, or for an array of
   values the dialect's JSON. */
-(NSString *)_columnTypeForAttribute:(NSAttributeDescription *)attribute {
   if(arrayElementType(attribute)!=NSUndefinedAttributeType)
    return [self arrayColumnType];

   return [self columnTypeForAttributeType:[attribute attributeType]];
}

/* The DDL for one column of the layout above. */
-(NSString *)columnDefinitionFromSpec:(NSDictionary *)spec {
   NSString *name=[spec objectForKey:@"name"];
   NSString *type=[spec objectForKey:@"type"];
   NSString *generatedFrom=[spec objectForKey:@"generatedFrom"];

   if([name isEqualToString:@"Z_PK"])
    return [NSString stringWithFormat:@"%@ %@ PRIMARY KEY",quoted(name),type];
   if(generatedFrom!=nil)
    return [NSString stringWithFormat:@"%@ %@ GENERATED ALWAYS AS (%@) STORED",quoted(name),type,quoted(generatedFrom)];

   return [NSString stringWithFormat:@"%@ %@",quoted(name),type];
}

-(BOOL)_createSchema:(NSError **)error {
   NSMutableDictionary *entitiesByName=[NSMutableDictionary dictionary];
   NSMutableArray      *sortedEntities=[NSMutableArray array];

   for(NSEntityDescription *entity in [self _storeEntities])
    [entitiesByName setObject:entity forKey:[entity name]];

   for(NSString *name in [[entitiesByName allKeys] sortedArrayUsingSelector:@selector(compare:)])
    [sortedEntities addObject:[entitiesByName objectForKey:name]];

   /* Entity IDs are assigned in name order, starting at 1. */
   long long nextID=1;

   for(NSEntityDescription *entity in sortedEntities)
    [self _registerEntityID:nextID++ forName:[entity name]];

   if(![self command:[NSString stringWithFormat:@"CREATE TABLE IF NOT EXISTS \"Z_METADATA\" (\"Z_VERSION\" %@ PRIMARY KEY, \"Z_UUID\" %@, \"Z_PLIST\" %@)",[self _integerType],[self _textType],[self _blobType]] parameters:nil error:error])
    return NO;

   if(![self command:[NSString stringWithFormat:@"CREATE TABLE IF NOT EXISTS \"Z_PRIMARYKEY\" (\"Z_ENT\" %@ PRIMARY KEY, \"Z_NAME\" %@, \"Z_SUPER\" %@, \"Z_MAX\" %@)",[self _integerType],[self _textType],[self _integerType],[self _bigIntegerType]] parameters:nil error:error])
    return NO;

   for(NSEntityDescription *entity in sortedEntities){
    NSEntityDescription *superentity=[entity superentity];
    long long            superID=(superentity!=nil)?[self _entityIDForEntity:superentity]:0;
    NSArray             *parameters=[NSArray arrayWithObjects:
                                        [NSString stringWithFormat:@"%lld",[self _entityIDForEntity:entity]],
                                        [entity name],
                                        [NSString stringWithFormat:@"%lld",superID],
                                        nil];

    if(![self command:@"INSERT INTO \"Z_PRIMARYKEY\" (\"Z_ENT\", \"Z_NAME\", \"Z_SUPER\", \"Z_MAX\") VALUES ($1, $2, $3, 0)" parameters:parameters error:error])
     return NO;
   }

   NSMutableSet *createdJoinTables=[NSMutableSet set];

   for(NSEntityDescription *entity in sortedEntities){
    /* One table per root entity, holding the whole entity subtree. */
    if([entity superentity]==nil){
     NSMutableArray *columns=[NSMutableArray array];

     for(NSDictionary *spec in [self _columnSpecsForRootEntity:entity amongEntities:sortedEntities])
      [columns addObject:[self columnDefinitionFromSpec:spec]];

     NSString *sql=[NSString stringWithFormat:@"CREATE TABLE IF NOT EXISTS %@ (%@)",quoted(tableNameForEntity(entity)),[columns componentsJoinedByString:@", "]];

     if(![self command:sql parameters:nil error:error])
      return NO;
    }

    /* Join tables for many-to-many (and inverse-less to-many). */
    for(NSRelationshipDescription *candidate in [[entity relationshipsByName] allValues]){
     if(!relationshipUsesJoinTable(candidate))
      continue;

     /* The canonical side, whichever side the dictionary gives first:
        the columns, key and index come out the same every time. */
     NSRelationshipDescription *relationship=[self _canonicalJoinRelationship:candidate];
     NSDictionary *join=[self _joinSpecForRelationship:relationship];
     NSString     *table=[join objectForKey:@"table"];

     if([createdJoinTables containsObject:table])
      continue;
     [createdJoinTables addObject:table];

     NSMutableString *joinColumns=[NSMutableString stringWithFormat:@"%@ %@, %@ %@",
                                                                    quoted([join objectForKey:@"ownerColumn"]),[self _bigIntegerType],
                                                                    quoted([join objectForKey:@"destinationColumn"]),[self _bigIntegerType]];

     if([relationship isOrdered])
      [joinColumns appendFormat:@", %@ %@",quoted(orderColumnForRelationship(relationship)),[self _bigIntegerType]];
     if([[relationship inverseRelationship] isOrdered])
      [joinColumns appendFormat:@", %@ %@",quoted(memberOrderColumnForRelationship(relationship)),[self _bigIntegerType]];

     NSString *sql=[NSString stringWithFormat:@"CREATE TABLE IF NOT EXISTS %@ (%@, PRIMARY KEY (%@, %@))",
                                              quoted(table),joinColumns,
                                              quoted([join objectForKey:@"ownerColumn"]),
                                              quoted([join objectForKey:@"destinationColumn"])];

     if(![self command:sql parameters:nil error:error])
      return NO;
    }
   }

   return [self _createIndexesForEntities:sortedEntities error:error];
}

-(BOOL)_loadEntityIDs:(NSError **)error {
   id<CDSQLResult> result=[self execute:@"SELECT \"Z_ENT\", \"Z_NAME\" FROM \"Z_PRIMARYKEY\"" parameters:nil error:error];

   if(result==nil)
    return NO;

   int i,count=(int)[result rowCount];

   for(i=0;i<count;i++)
    if(![result isNullAtRow:i column:1])
     [self _registerEntityID:[result longLongAtRow:i column:0]
                     forName:[result stringAtRow:i column:1]];

   
   return YES;
}

-(BOOL)loadMetadata:(NSError **)error {
   if(![self openConnectionWithURL:[self URL] options:[self options] error:error])
    return NO;

   id trackingOption=[[self options] objectForKey:NSPersistentHistoryTrackingKey];
   id postOption=[[self options] objectForKey:NSPersistentStoreRemoteChangeNotificationPostOptionKey];

   _historyTracking=[trackingOption respondsToSelector:@selector(boolValue)] && [trackingOption boolValue];
   _postsRemoteChangeNotification=[postOption respondsToSelector:@selector(boolValue)] && [postOption boolValue];

   /* Opening is done inside one transaction holding an advisory lock on
      this schema, so that two processes opening the same new store cannot
      both decide it is empty and both create it.  The lock is taken for the
      transaction, so it is released by the COMMIT (or by a rollback, or by
      the connection dying) without any unlock of ours.
 
      Everything the winner writes - the tables, the Z_PRIMARYKEY rows and
      the metadata - lands in that one transaction, so the loser either sees
      a store with nothing in it (and takes the lock next) or sees all of
      it. */
   if(![self command:@"BEGIN" parameters:nil error:error])
    return NO;

   if(![self takeCreationLockWithError:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    [self releaseCreationLock];
    return NO;
   }

   if([self tableExists:@"Z_METADATA"]){
    NSDictionary *metadata=[self _readMetadataWithError:error];

    if(metadata==nil){
     [self command:@"ROLLBACK" parameters:nil error:NULL];
     [self releaseCreationLock];
     return NO;
    }

    [super setMetadata:metadata];

    if(![self _loadEntityIDs:error]){
     [self command:@"ROLLBACK" parameters:nil error:NULL];
     [self releaseCreationLock];
     return NO;
    }

    if(![self _upgradeColumnNamesOfStoreWithMetadata:metadata error:error]){
     [self command:@"ROLLBACK" parameters:nil error:NULL];
     [self releaseCreationLock];
     return NO;
    }

    /* The store was written by some model; if it was not this one, either
       bring the schema into line or refuse, as the coordinator would.  It
       happens inside the same locked transaction as creation, so two
       clients opening an out-of-date store cannot migrate it at once. */
    if([self _needsMigrationForMetadata:metadata]){
     id migrateOption=[[self options] objectForKey:CDSQLStoreMigrateSchemaOption];

     if(!([migrateOption respondsToSelector:@selector(boolValue)] && [migrateOption boolValue])){
      if(error!=NULL)
       *error=[NSError errorWithDomain:NSCocoaErrorDomain
                                  code:NSPersistentStoreIncompatibleVersionHashError
                              userInfo:[NSDictionary dictionaryWithObject:@"The model used to open the store is incompatible with the one used to create the store.  Pass CDSQLStoreMigrateSchemaOption to migrate it in place."
                                                                   forKey:NSLocalizedDescriptionKey]];
      [self command:@"ROLLBACK" parameters:nil error:NULL];
      [self releaseCreationLock];
      return NO;
     }

     if(![self _migrateSchemaWithError:error]){
      [self command:@"ROLLBACK" parameters:nil error:NULL];
      [self releaseCreationLock];
      return NO;
     }
    }

    if(![self _convertExternalColumnsWithError:error] || ![self _convertArrayColumnsWithError:error] || ![self _prepareHistoryTracking:error]){
     [self command:@"ROLLBACK" parameters:nil error:NULL];
     [self _finishExternalDataOfRequestSucceeding:NO];
     [self releaseCreationLock];
     return NO;
    }

    BOOL committed=[self command:@"COMMIT" parameters:nil error:error];

    [self _finishExternalDataOfRequestSucceeding:committed];
    [self releaseCreationLock];

    return committed;
   }

   /* An empty database: create the schema and stamp the metadata with the
      version hashes of the model in use, so compatibility can be checked
      when the store is reopened later. */
   if(![self _createSchema:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    [self releaseCreationLock];
    return NO;
   }

   NSManagedObjectModel *model=[[self persistentStoreCoordinator] managedObjectModel];
   NSMutableDictionary  *versionHashes=[NSMutableDictionary dictionary];

   for(NSEntityDescription *entity in [self _storeEntities])
    [versionHashes setObject:[entity versionHash] forKey:[entity name]];

   NSMutableDictionary *binaryColumns=[NSMutableDictionary dictionary];
   NSMutableSet        *externalColumns=[NSMutableSet set];

   [self _binaryColumns:binaryColumns external:externalColumns];

   NSDictionary *metadata=[NSDictionary dictionaryWithObjectsAndKeys:
                              [self type],NSStoreTypeKey,
                              [[NSUUID UUID] UUIDString],NSStoreUUIDKey,
                              versionHashes,NSStoreModelVersionHashesKey,
                              [[model versionIdentifiers] allObjects],NSStoreModelVersionIdentifiersKey,
                              [[externalColumns allObjects] sortedArrayUsingSelector:@selector(compare:)],CDSQLExternalColumnsKey,
                              [self _arrayColumns:nil],CDSQLArrayColumnsKey,
                              nil];

   [super setMetadata:metadata];

   if(![self _writeMetadata:metadata error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    [self releaseCreationLock];
    return NO;
   }

   if(![self _prepareHistoryTracking:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    [self releaseCreationLock];
    return NO;
   }

   if(![self command:@"COMMIT" parameters:nil error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    [self releaseCreationLock];
    return NO;
   }

   [self releaseCreationLock];

   return YES;
}

/* ------------------------------------------------------------------ */
#pragma mark - Predicates
/* ------------------------------------------------------------------ */

/* A bound parameter is the text form of the value; the placeholder is its
   1-based position, which is why bindings are appended in the same order the
   SQL mentioning them is built. */
static NSString *placeholderForBinding(NSMutableArray *bindings,NSPropertyDescription *property,id value){
   NSString *text;

   if([property isKindOfClass:[NSAttributeDescription class]])
    text=textParameterForAttribute((NSAttributeDescription *)property,value);
   else /* to-one relationship: the destination row's Z_PK */
    text=[NSString stringWithFormat:@"%lld",[value longLongValue]];

   [bindings addObject:(text!=nil)?(id)text:(id)[NSNull null]];

   return [NSString stringWithFormat:@"$%lu",(unsigned long)[bindings count]];
}

/* Some NSPredicate implementations hand back constant values still wrapped
   in constant NSExpressions; unwrap them. */
static id resolvedConstantValue(id value){
   while([value isKindOfClass:[NSExpression class]] &&
         [(NSExpression *)value expressionType]==NSConstantValueExpressionType)
    value=[(NSExpression *)value constantValue];

   return value;
}

/* Whether an expression is SELF - the row itself.
 
   Apple reports NSEvaluatedObjectExpressionType for it.  GNUstep's base
   builds a GSEvaluatedObjectExpression whose -expressionType answers 0
   (NSConstantValueExpressionType), so the type alone is not a reliable
   test; both render as "SELF", and a key path literally named SELF means
   the same thing anyway. */
static BOOL expressionIsSelf(NSExpression *expression){
   if([expression expressionType]==NSEvaluatedObjectExpressionType)
    return YES;

   return [[expression description] isEqualToString:@"SELF"];
}

static NSArray *constantCollectionFromExpression(NSExpression *expression){
   id raw=nil;

   if([expression expressionType]==NSConstantValueExpressionType)
    raw=[expression constantValue];
   else if([expression respondsToSelector:@selector(collection)])
    raw=[expression performSelector:@selector(collection)];

   if(![raw isKindOfClass:[NSArray class]] && ![raw isKindOfClass:[NSSet class]])
    return nil;

   NSMutableArray *result=[NSMutableArray array];

   for(id element in raw){
    id value=resolvedConstantValue(element);

    if(value==nil || value==[NSNull null] || [value isKindOfClass:[NSExpression class]])
     return nil;

    [result addObject:value];
   }

   return result;
}

/* A finite number a constant expression has, into value. */
static BOOL constantNumberOfExpression(id expression,double *value){
   id constant=resolvedConstantValue(expression);

   if(![constant isKindOfClass:[NSNumber class]] || !isfinite([constant doubleValue]))
    return NO;
   *value=[constant doubleValue];
   return YES;
}

/* Narrows the bounds of keyPath, [low, high], to those given. */
static void narrowBounds(NSMutableDictionary *bounds,NSString *keyPath,double low,double high){
   NSArray *known=[bounds objectForKey:keyPath];

   if(known!=nil){
    low=MAX(low,[[known objectAtIndex:0] doubleValue]);
    high=MIN(high,[[known objectAtIndex:1] doubleValue]);
   }
   [bounds setObject:[NSArray arrayWithObjects:[NSNumber numberWithDouble:low],[NSNumber numberWithDouble:high],nil] forKey:keyPath];
}

/* The bounds every row a predicate keeps lies within, by key path, into
   bounds: of each comparison ANDed at its top of a key path with a
   number, and of each that keeps the points within a distance of one,
   those of the circle's box.  As the framework's SQLite store finds them
   for its R-trees. */
static void collectBoundsOfPredicate(NSPredicate *predicate,NSMutableDictionary *bounds){
   if([predicate isKindOfClass:[NSCompoundPredicate class]]){
    if([(NSCompoundPredicate *)predicate compoundPredicateType]==NSAndPredicateType)
     for(NSPredicate *each in [(NSCompoundPredicate *)predicate subpredicates])
      collectBoundsOfPredicate(each,bounds);
    return;
   }
   if(![predicate isKindOfClass:[NSComparisonPredicate class]])
    return;

   NSComparisonPredicate  *comparison=(NSComparisonPredicate *)predicate;
   NSExpression           *lhs=[comparison leftExpression];
   NSExpression           *rhs=[comparison rightExpression];
   NSPredicateOperatorType operator=[comparison predicateOperatorType];
   double                  low=-INFINITY,high=INFINITY,value;

   if([comparison comparisonPredicateModifier]!=NSDirectPredicateModifier)
    return;

   /* 5 > x is x < 5. */
   if([lhs expressionType]==NSConstantValueExpressionType && operator!=NSBetweenPredicateOperatorType){
    NSExpression *swap=lhs;

    lhs=rhs;
    rhs=swap;
    switch(operator){
     case NSLessThanPredicateOperatorType: operator=NSGreaterThanPredicateOperatorType; break;
     case NSLessThanOrEqualToPredicateOperatorType: operator=NSGreaterThanOrEqualToPredicateOperatorType; break;
     case NSGreaterThanPredicateOperatorType: operator=NSLessThanPredicateOperatorType; break;
     case NSGreaterThanOrEqualToPredicateOperatorType: operator=NSLessThanOrEqualToPredicateOperatorType; break;
     default: break;
    }
   }

   switch(operator){
    case NSLessThanPredicateOperatorType:
    case NSLessThanOrEqualToPredicateOperatorType:
     if(!constantNumberOfExpression(rhs,&high))
      return;
     break;
    case NSGreaterThanPredicateOperatorType:
    case NSGreaterThanOrEqualToPredicateOperatorType:
     if(!constantNumberOfExpression(rhs,&low))
      return;
     break;
    case NSEqualToPredicateOperatorType:
     if(!constantNumberOfExpression(rhs,&value))
      return;
     low=high=value;
     break;
    case NSBetweenPredicateOperatorType:{
     NSArray *range=constantCollectionFromExpression(rhs);

     if([range count]!=2 || !constantNumberOfExpression([range objectAtIndex:0],&low) || !constantNumberOfExpression([range objectAtIndex:1],&high))
      return;
     break;
    }
    default:
     return;
   }

   if([lhs expressionType]==NSKeyPathExpressionType){
    narrowBounds(bounds,[lhs keyPath],low,high);
    return;
   }

   /* Points within a distance of one, whose box is the circle's. */
   if(!isDistanceExpression(lhs) || !isfinite(high) || [[lhs operand] expressionType]!=NSKeyPathExpressionType || [[lhs arguments] count]!=2)
    return;

   double point[2],box[4];
   int    longitudes;

   if(!constantNumberOfExpression([[lhs arguments] objectAtIndex:0],&point[0]) ||
      !constantNumberOfExpression([[lhs arguments] objectAtIndex:1],&point[1]) ||
      (longitudes=distanceBounds(point[0],point[1],high,box))<0)
    return;

   NSString *location=[[lhs operand] keyPath];

   narrowBounds(bounds,[location stringByAppendingString:@".latitude"],box[0],box[1]);
   if(longitudes)
    narrowBounds(bounds,[location stringByAppendingString:@".longitude"],box[2],box[3]);
}

/* How a wildcard match is spelled, and whether case folding is a matter of
   operator or of collation, is the dialect's business; what has to be
   escaped inside the pattern is not. */
static NSString *escapedLikePattern(NSString *string){
   NSMutableString *result=[NSMutableString stringWithString:string];

   [result replaceOccurrencesOfString:@"\\" withString:@"\\\\" options:0 range:NSMakeRange(0,[result length])];
   [result replaceOccurrencesOfString:@"%" withString:@"\\%" options:0 range:NSMakeRange(0,[result length])];
   [result replaceOccurrencesOfString:@"_" withString:@"\\_" options:0 range:NSMakeRange(0,[result length])];

   return result;
}


-(NSString *)_patternMatchClauseForColumn:(NSString *)column constant:(NSString *)constant caseInsensitive:(BOOL)caseInsensitive prefix:(NSString *)prefix suffix:(NSString *)suffix bindings:(NSMutableArray *)bindings attribute:(NSAttributeDescription *)attribute {
   NSString *pattern=[NSString stringWithFormat:@"%@%@%@",prefix,escapedLikePattern(constant),suffix];
   NSString *placeholder=placeholderForBinding(bindings,attribute,pattern);

   return caseInsensitive
       ?[self caseInsensitiveLikeClauseForColumn:column placeholder:placeholder]
       :[self caseSensitiveLikeClauseForColumn:column placeholder:placeholder];
}

-(NSNumber *)_primaryKeyForRelationshipConstant:(id)value {
   NSManagedObjectID *objectID=nil;

   if([value isKindOfClass:[NSManagedObjectID class]])
    objectID=value;
   else if([value isKindOfClass:[NSManagedObject class]])
    objectID=[value objectID];
   else
    return nil;

   if([objectID isTemporaryID] || [objectID persistentStore]!=self)
    return nil;

   return [NSNumber numberWithLongLong:primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID])];
}

/* The alias the fetched entity's own table carries, which correlated
   subqueries refer back to. */
static NSString * const CDSQLOuterAlias=@"t0";

/* Walks the relationship segments of a key path, building the FROM and
   correlation fragments of an EXISTS subquery that reaches the last
   destination table.  Answers the alias of that table (and its entity), or
   nil when the path is not one this store can follow in SQL.
 
   Correlating back to the query's own table by name - rather than joining
   it into the outer SELECT - keeps the outer query untouched: no alias to
   thread through the rest of the translator, and no DISTINCT needed when a
   to-many is crossed. */
-(NSString *)_joinChainForSegments:(NSArray *)segments
                            entity:(NSEntityDescription *)entity
                        outerTable:(NSString *)outerTable
                            prefix:(NSString *)prefix
                              from:(NSMutableArray *)from
                             where:(NSMutableArray *)where
                        lastEntity:(NSEntityDescription **)lastEntity
                     crossedToMany:(BOOL *)crossedToMany {
   NSEntityDescription *current=entity;
   NSString            *currentRef=outerTable;
   NSUInteger           index=0;

   for(NSString *segment in segments){
    NSRelationshipDescription *relationship=[propertiesForEntityChain(current) objectForKey:segment];

    if(![relationship isKindOfClass:[NSRelationshipDescription class]])
     return nil;

    NSEntityDescription *destination=[relationship destinationEntity];
    NSString            *alias=[NSString stringWithFormat:@"%@%lu",prefix,(unsigned long)index];

    if(![relationship isToMany]){
     /* A foreign key on this side points at the destination's row. */
     [from addObject:[NSString stringWithFormat:@"%@ %@",quoted(tableNameForEntity(destination)),alias]];
     [where addObject:[NSString stringWithFormat:@"%@.\"Z_PK\" = %@.%@",alias,currentRef,quoted(columnOfProperty(relationship))]];
    }
    else {
     if(crossedToMany!=NULL)
      *crossedToMany=YES;

     if(relationshipUsesJoinTable(relationship)){
      NSDictionary *join=[self _joinSpecForRelationship:relationship];
      NSString     *joinAlias=[NSString stringWithFormat:@"%@t%lu",prefix,(unsigned long)index];

      [from addObject:[NSString stringWithFormat:@"%@ %@",quoted([join objectForKey:@"table"]),joinAlias]];
      [from addObject:[NSString stringWithFormat:@"%@ %@",quoted(tableNameForEntity(destination)),alias]];
      [where addObject:[NSString stringWithFormat:@"%@.%@ = %@.\"Z_PK\"",joinAlias,quoted([join objectForKey:@"ownerColumn"]),currentRef]];
      [where addObject:[NSString stringWithFormat:@"%@.\"Z_PK\" = %@.%@",alias,joinAlias,quoted([join objectForKey:@"destinationColumn"])]];
     }
     else {
      /* The foreign key lives on the destination's row. */
      NSRelationshipDescription *inverse=[relationship inverseRelationship];

      NSString *onlyDestination=[self _onlyRowsOfEntity:destination column:[NSString stringWithFormat:@"%@.\"Z_ENT\"",alias]];

      [from addObject:[NSString stringWithFormat:@"%@ %@",quoted(tableNameForEntity(destination)),alias]];
      [where addObject:[NSString stringWithFormat:@"%@.%@ = %@.\"Z_PK\"",alias,quoted(columnOfProperty(inverse)),currentRef]];
      if(onlyDestination!=nil)
       [where addObject:onlyDestination];
     }
    }

    current=destination;
    currentRef=alias;
    index++;
   }

   if(lastEntity!=NULL)
    *lastEntity=current;

   return currentRef;
}

/* The SQL for comparing one column against the predicate's constant.  The
   column is named by the caller, which is what lets the same code serve a
   local attribute and one reached across a relationship (where it belongs
   to a table inside an EXISTS subquery). */
-(NSString *)_clauseForColumn:(NSString *)column
                    attribute:(NSAttributeDescription *)attribute
                     operator:(NSPredicateOperatorType)operator
              caseInsensitive:(BOOL)caseInsensitive
                     constant:(id)constant
                rhsExpression:(NSExpression *)rhs
                     bindings:(NSMutableArray *)bindings {
   /* "is it set" is exact for every type, whatever the column holds, and
      needs no value to compare against. */
   if(constant==nil && (operator==NSEqualToPredicateOperatorType || operator==NSNotEqualToPredicateOperatorType))
    return [NSString stringWithFormat:@"%@ IS %@NULL",column,(operator==NSEqualToPredicateOperatorType)?@"":@"NOT "];

   /* Equality admits more types than ordering does. */
   switch(operator){
    case NSEqualToPredicateOperatorType:
    case NSNotEqualToPredicateOperatorType:
    case NSInPredicateOperatorType:
     if(!attributeEqualityIsExactInSQL(attribute))
      return nil;
     break;
    default:
     if(!attributeComparesExactlyInSQL(attribute))
      return nil;
     break;
   }

   /* A UUID column is compared with UUIDs only. */
   if([attribute attributeType]==NSUUIDAttributeType){
    NSArray *values=(operator==NSInPredicateOperatorType || operator==NSBetweenPredicateOperatorType)?constantCollectionFromExpression(rhs):(constant!=nil?[NSArray arrayWithObject:constant]:[NSArray array]);

    if(values==nil)
     return nil;
    for(id value in values)
     if(![value isKindOfClass:[NSUUID class]])
      return nil;
   }

   /* String matching applies to text columns only. */
   switch(operator){
    case NSLikePredicateOperatorType:
    case NSMatchesPredicateOperatorType:
    case NSBeginsWithPredicateOperatorType:
    case NSEndsWithPredicateOperatorType:
    case NSContainsPredicateOperatorType:
     if([attribute attributeType]!=NSStringAttributeType || ![constant isKindOfClass:[NSString class]])
      return nil;
     break;
    default:
     break;
   }

   /* There is no per-comparison COLLATE NOCASE here; case-insensitive
      equality is expressed by folding both sides. */
   BOOL folded=(caseInsensitive && [attribute attributeType]==NSStringAttributeType);

   if(caseInsensitive && !folded)
    return nil;

   NSString *comparand=folded?[NSString stringWithFormat:@"LOWER(%@)",column]:column;

   switch(operator){

    case NSEqualToPredicateOperatorType: {

     NSString *placeholder=placeholderForBinding(bindings,attribute,constant);

     return [NSString stringWithFormat:@"%@ = %@",comparand,folded?[NSString stringWithFormat:@"LOWER(%@)",placeholder]:placeholder];
    }

    case NSNotEqualToPredicateOperatorType: {
     /* NULL rows do not match a != constant comparison (SQL NULL
        semantics), as in Apple's SQLite store. */
     NSString *placeholder=placeholderForBinding(bindings,attribute,constant);

     return [NSString stringWithFormat:@"%@ <> %@",comparand,folded?[NSString stringWithFormat:@"LOWER(%@)",placeholder]:placeholder];
    }

    case NSLessThanPredicateOperatorType:
    case NSLessThanOrEqualToPredicateOperatorType:
    case NSGreaterThanPredicateOperatorType:
    case NSGreaterThanOrEqualToPredicateOperatorType: {
     if(constant==nil || caseInsensitive)
      return nil;

     NSString *operatorSQL=(operator==NSLessThanPredicateOperatorType)?@"<":
                           (operator==NSLessThanOrEqualToPredicateOperatorType)?@"<=":
                           (operator==NSGreaterThanPredicateOperatorType)?@">":@">=";
     NSString *placeholder=placeholderForBinding(bindings,attribute,constant);

     return [NSString stringWithFormat:@"%@ %@ %@",[self codePointOrderedColumn:column isText:([attribute attributeType]==NSStringAttributeType)],operatorSQL,placeholder];
    }

    case NSInPredicateOperatorType: {
     if(caseInsensitive)
      return nil;

     NSArray *elements=constantCollectionFromExpression(rhs);

     if(elements==nil)
      return nil;

     NSUInteger count=[elements count];

     if(count==0)
      return @"FALSE";

     /* Every element is one bound parameter, and a statement may carry
        only so many - the rest of the predicate has used some of them
        already. */
     if(count+[bindings count]>[self maximumBoundParameters])
      return nil;

     NSMutableArray *placeholders=[NSMutableArray array];

     for(id element in elements)
      [placeholders addObject:placeholderForBinding(bindings,attribute,element)];

     return [NSString stringWithFormat:@"%@ IN (%@)",column,[placeholders componentsJoinedByString:@", "]];
    }

    case NSBetweenPredicateOperatorType: {
     if(caseInsensitive)
      return nil;

     NSArray *elements=constantCollectionFromExpression(rhs);

     if([elements count]!=2)
      return nil;

     NSString *lower=placeholderForBinding(bindings,attribute,[elements objectAtIndex:0]);
     NSString *upper=placeholderForBinding(bindings,attribute,[elements objectAtIndex:1]);

     return [NSString stringWithFormat:@"%@ BETWEEN %@ AND %@",[self codePointOrderedColumn:column isText:([attribute attributeType]==NSStringAttributeType)],lower,upper];
    }

    case NSBeginsWithPredicateOperatorType:
     return [self _patternMatchClauseForColumn:column constant:constant caseInsensitive:caseInsensitive prefix:@"" suffix:@"%" bindings:bindings attribute:attribute];

    case NSEndsWithPredicateOperatorType:
     return [self _patternMatchClauseForColumn:column constant:constant caseInsensitive:caseInsensitive prefix:@"%" suffix:@"" bindings:bindings attribute:attribute];

    case NSContainsPredicateOperatorType:
     return [self _patternMatchClauseForColumn:column constant:constant caseInsensitive:caseInsensitive prefix:@"%" suffix:@"%" bindings:bindings attribute:attribute];

    case NSLikePredicateOperatorType: {
     /* NSPredicate LIKE wildcards: * (any sequence) and ? (any single
        character); SQL's are % and _. */
     NSMutableString *pattern=[NSMutableString stringWithString:escapedLikePattern(constant)];

     [pattern replaceOccurrencesOfString:@"*" withString:@"%" options:0 range:NSMakeRange(0,[pattern length])];
     [pattern replaceOccurrencesOfString:@"?" withString:@"_" options:0 range:NSMakeRange(0,[pattern length])];

     NSString *placeholder=placeholderForBinding(bindings,attribute,pattern);

     return caseInsensitive
         ?[self caseInsensitiveLikeClauseForColumn:column placeholder:placeholder]
         :[self caseSensitiveLikeClauseForColumn:column placeholder:placeholder];
    }

    case NSMatchesPredicateOperatorType: {
     /* The server's own regular expressions, where the dialect can say
        exactly the same thing in them (see "Regular expressions"). */
     if(![self respondsToSelector:@selector(regularExpressionForPattern:caseInsensitive:)])
      return nil;

     NSString *pattern=[self regularExpressionForPattern:constant caseInsensitive:caseInsensitive];

     if(pattern==nil)
      return nil;

     NSString *placeholder=placeholderForBinding(bindings,attribute,pattern);

     return [self regularExpressionClauseForColumn:column placeholder:placeholder caseInsensitive:caseInsensitive];
    }

    default:
     return nil;
   }
}

/* ------------------------------------------------------------------ */
#pragma mark - Asking inside an array of values
/* ------------------------------------------------------------------ */

/* One element compared with the predicate's constant, the element being
   `value` (valueOfArrayElement:).  It is a column comparison, with two
   differences in what NSPredicate means for an element: != holds for a
   null element, which has no value to be equal to; and a comparison with
   nil is left to memory, where the frameworks do not agree (gnustep-base
   has a null element equal to nil, Apple's has nothing equal to it). */
-(NSString *)_clauseForElement:(NSString *)value
                   elementType:(NSAttributeType)elementType
                      operator:(NSPredicateOperatorType)operator
               caseInsensitive:(BOOL)caseInsensitive
                      constant:(id)constant
                 rhsExpression:(NSExpression *)rhs
                      bindings:(NSMutableArray *)bindings {
   BOOL rhsIsCollection=(operator==NSInPredicateOperatorType || operator==NSBetweenPredicateOperatorType);

   if(!rhsIsCollection && constant==nil)
    return nil;

   NSString *clause=[self _clauseForColumn:value
                                 attribute:elementAttribute(elementType)
                                  operator:operator
                           caseInsensitive:caseInsensitive
                                  constant:constant
                             rhsExpression:rhs
                                  bindings:bindings];

   if(clause!=nil && operator==NSNotEqualToPredicateOperatorType)
    clause=[NSString stringWithFormat:@"(%@ IS NULL OR %@)",value,clause];

   return clause;
}

/* ANY or ALL of an array's elements against a constant: how many elements
   hold for it, or for ALL fail it.  ALL is "none fails it", which holds
   for an empty array and for none at all, as it does in memory; ANY holds
   for neither.  A count rather than EXISTS, which MySQL 8.4 answers wrongly
   over JSON_TABLE - false for every row - and an array is small. */
-(NSString *)_clauseForArrayColumn:(NSString *)column
                       elementType:(NSAttributeType)elementType
                          modifier:(NSComparisonPredicateModifier)modifier
                          operator:(NSPredicateOperatorType)operator
                   caseInsensitive:(BOOL)caseInsensitive
                          constant:(id)constant
                     rhsExpression:(NSExpression *)rhs
                          bindings:(NSMutableArray *)bindings {
   NSString *clause=[self _clauseForElement:[self valueOfArrayElement:@"e" elementType:elementType]
                                elementType:elementType
                                   operator:operator
                            caseInsensitive:caseInsensitive
                                   constant:constant
                              rhsExpression:rhs
                                   bindings:bindings];

   if(clause==nil)
    return nil;

   NSString *elements=[self elementsOfArrayColumn:column elementType:elementType alias:@"e"];

   if(modifier==NSAllPredicateModifier)
    return [NSString stringWithFormat:@"(SELECT COUNT(*) FROM %@ WHERE (%@) IS NOT TRUE) = 0",elements,clause];

   return [NSString stringWithFormat:@"(SELECT COUNT(*) FROM %@ WHERE %@) > 0",elements,clause];
}

/* The predicate of SUBQUERY(tags, $t, ...) over an array, against its
   element: $t itself, compared with constants. */
-(NSString *)_translateElementPredicate:(NSPredicate *)predicate
                               variable:(NSString *)variable
                            elementType:(NSAttributeType)elementType
                                  value:(NSString *)value
                               bindings:(NSMutableArray *)bindings {
   if([predicate isKindOfClass:[NSCompoundPredicate class]]){
    NSCompoundPredicate *compound=(NSCompoundPredicate *)predicate;
    NSMutableArray      *clauses=[NSMutableArray array];

    for(NSPredicate *subpredicate in [compound subpredicates]){
     NSString *clause=[self _translateElementPredicate:subpredicate variable:variable elementType:elementType value:value bindings:bindings];

     if(clause==nil)
      return nil;
     [clauses addObject:clause];
    }

    switch([compound compoundPredicateType]){
     case NSNotPredicateType:
      return ([clauses count]==1)?[NSString stringWithFormat:@"NOT (%@)",[clauses objectAtIndex:0]]:nil;
     case NSAndPredicateType:
      return ([clauses count]==0)?@"TRUE":[NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" AND "]];
     case NSOrPredicateType:
      return ([clauses count]==0)?@"FALSE":[NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" OR "]];
     default:
      return nil;
    }
   }

   if(![predicate isKindOfClass:[NSComparisonPredicate class]])
    return nil;

   NSComparisonPredicate  *comparison=(NSComparisonPredicate *)predicate;
   NSComparisonPredicateOptions options=[comparison options];
   NSExpression           *lhs=[comparison leftExpression];
   NSExpression           *rhs=[comparison rightExpression];
   NSPredicateOperatorType operator=[comparison predicateOperatorType];

   if([comparison comparisonPredicateModifier]!=NSDirectPredicateModifier || (options&~NSCaseInsensitivePredicateOption)!=0)
    return nil;

   /* Written the other way around: 'a' == $t. */
   if([lhs expressionType]==NSConstantValueExpressionType && [rhs expressionType]==NSVariableExpressionType){
    NSExpression *swap=lhs; lhs=rhs; rhs=swap;

    switch(operator){
     case NSLessThanPredicateOperatorType:            operator=NSGreaterThanPredicateOperatorType; break;
     case NSLessThanOrEqualToPredicateOperatorType:   operator=NSGreaterThanOrEqualToPredicateOperatorType; break;
     case NSGreaterThanPredicateOperatorType:         operator=NSLessThanPredicateOperatorType; break;
     case NSGreaterThanOrEqualToPredicateOperatorType:operator=NSLessThanOrEqualToPredicateOperatorType; break;
     case NSEqualToPredicateOperatorType:
     case NSNotEqualToPredicateOperatorType:
      break;
     default:
      return nil;
    }
   }

   if([lhs expressionType]!=NSVariableExpressionType || ![[lhs variable] isEqualToString:variable])
    return nil;

   BOOL rhsIsCollection=(operator==NSInPredicateOperatorType || operator==NSBetweenPredicateOperatorType);

   if(!rhsIsCollection && [rhs expressionType]!=NSConstantValueExpressionType)
    return nil;

   id constant=rhsIsCollection?nil:resolvedConstantValue([rhs constantValue]);

   if(constant==[NSNull null])
    constant=nil;
   if([constant isKindOfClass:[NSExpression class]])
    return nil;

   return [self _clauseForElement:value
                      elementType:elementType
                         operator:operator
                  caseInsensitive:((options&NSCaseInsensitivePredicateOption)!=0)
                         constant:constant
                    rhsExpression:rhs
                         bindings:bindings];
}

/* How many elements an array has - all of them, or those SUBQUERY's
   predicate holds for - or NULL for no array at all, whose count in memory
   is nil too. */
-(NSString *)_countOfArrayColumn:(NSString *)column
                     elementType:(NSAttributeType)elementType
                        variable:(NSString *)variable
                  innerPredicate:(NSPredicate *)innerPredicate
                        bindings:(NSMutableArray *)bindings {
   if(innerPredicate==nil)
    return [self lengthOfArrayColumn:column];

   NSString *clause=[self _translateElementPredicate:innerPredicate
                                            variable:variable
                                         elementType:elementType
                                               value:[self valueOfArrayElement:@"e" elementType:elementType]
                                            bindings:bindings];

   if(clause==nil)
    return nil;

   return [NSString stringWithFormat:@"(CASE WHEN %@ IS NULL THEN NULL ELSE (SELECT COUNT(*) FROM %@ WHERE %@) END)",
                                     column,[self elementsOfArrayColumn:column elementType:elementType alias:@"e"],clause];
}

/* ------------------------------------------------------------------ */
#pragma mark - Counting a relationship
/* ------------------------------------------------------------------ */

/* "how many related rows are there" is a question SQL answers directly, as
   a correlated COUNT.  These spellings reach here:
 
     employees.@count > 2
     SUBQUERY(employees, $e, $e.age > 40).@count > 0
     count:(employees) > 2
     count:(SUBQUERY(employees, $e, $e.age > 40)) > 0
 
   The first is a key path ending in @count.  The second is an expression
   over a subquery that each Foundation builds in its own way, so it is
   read defensively.  The last two are the function count:, which is how
   ODataKit writes an OData any(), all() or $count. */

/* The key path an expression names relative to a subquery's variable, or
   nil: $e.age is a valueForKeyPath: function over the variable. */
-(NSString *)_keyPathOfExpression:(NSExpression *)expression forVariable:(NSString *)variable {
   if([expression expressionType]==NSKeyPathExpressionType){
    NSString *keyPath=[expression keyPath];

    /* Some frameworks flatten $e.age into the key path "e.age". */
    if(variable!=nil && [keyPath hasPrefix:[variable stringByAppendingString:@"."]])
     return [keyPath substringFromIndex:[variable length]+1];

    return (variable==nil)?keyPath:nil;
   }

   /* $e.age is a key path composition here and a valueForKeyPath: function
      on Apple; both are read, so the same store serves either. */
   if([expression expressionType]!=NSFunctionExpressionType){
    @try {
     NSExpression *left=[expression leftExpression];
     NSExpression *right=[expression rightExpression];

     if(left==nil || [left expressionType]!=NSVariableExpressionType)
      return nil;
     if(variable!=nil && ![[left variable] isEqualToString:variable])
      return nil;
     if([right expressionType]!=NSKeyPathExpressionType)
      return nil;

     return [right keyPath];
    } @catch(NSException *exception){
     return nil;
    }
   }

   NSString     *keyPath=nil;
   NSExpression *operand=nil;
   NSArray      *arguments=nil;

   @try {
    if(![[expression function] isEqualToString:@"valueForKeyPath:"])
     return nil;
    operand=[expression operand];
    arguments=[expression arguments];
   } @catch(NSException *exception){
    return nil;
   }

   if(operand==nil || [operand expressionType]!=NSVariableExpressionType || [arguments count]!=1)
    return nil;
   if(variable!=nil && ![[operand variable] isEqualToString:variable])
    return nil;

   NSExpression *argument=[arguments objectAtIndex:0];

   @try {
    keyPath=([argument expressionType]==NSKeyPathExpressionType)?[argument keyPath]:[argument description];
   } @catch(NSException *exception){
    return nil;
   }

   return keyPath;
}

/* The predicate inside SUBQUERY(...), against the row the subquery walks:
   its columns belong to `alias`, and its key paths are written $e.<name>. */
-(NSString *)_translateSubqueryPredicate:(NSPredicate *)predicate
                                variable:(NSString *)variable
                                  entity:(NSEntityDescription *)entity
                                   alias:(NSString *)alias
                                bindings:(NSMutableArray *)bindings {
   if([predicate isKindOfClass:[NSCompoundPredicate class]]){
    NSCompoundPredicate *compound=(NSCompoundPredicate *)predicate;
    NSMutableArray      *clauses=[NSMutableArray array];

    for(NSPredicate *subpredicate in [compound subpredicates]){
     NSString *clause=[self _translateSubqueryPredicate:subpredicate variable:variable entity:entity alias:alias bindings:bindings];

     if(clause==nil)
      return nil;

     [clauses addObject:clause];
    }

    switch([compound compoundPredicateType]){
     case NSNotPredicateType:
      return ([clauses count]==1)?[NSString stringWithFormat:@"NOT (%@)",[clauses objectAtIndex:0]]:nil;
     case NSAndPredicateType:
      return [NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" AND "]];
     case NSOrPredicateType:
      return [NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" OR "]];
     default:
      return nil;
    }
   }

   if(![predicate isKindOfClass:[NSComparisonPredicate class]])
    return nil;

   NSComparisonPredicate *comparison=(NSComparisonPredicate *)predicate;

   if([comparison comparisonPredicateModifier]!=NSDirectPredicateModifier)
    return nil;

   NSComparisonPredicateOptions options=[comparison options];

   if((options&~NSCaseInsensitivePredicateOption)!=0)
    return nil;

   NSString     *keyPath=[self _keyPathOfExpression:[comparison leftExpression] forVariable:variable];
   NSExpression *rhs=[comparison rightExpression];

   if(keyPath==nil || [keyPath rangeOfString:@"."].location!=NSNotFound)
    return nil;   /* one hop inside the subquery; anything deeper is left alone */

   NSPropertyDescription *property=[propertiesForEntityChain(entity) objectForKey:keyPath];

   if(!attributeHasColumn(property))
    return nil;

   BOOL rhsIsCollection=([comparison predicateOperatorType]==NSInPredicateOperatorType ||
                         [comparison predicateOperatorType]==NSBetweenPredicateOperatorType);
   id   constant=rhsIsCollection?nil:resolvedConstantValue([rhs constantValue]);

   if(!rhsIsCollection && [rhs expressionType]!=NSConstantValueExpressionType)
    return nil;
   if(constant==[NSNull null])
    constant=nil;

   return [self _clauseForColumn:[NSString stringWithFormat:@"%@.%@",alias,quoted(columnOfProperty(property))]
                       attribute:(NSAttributeDescription *)property
                        operator:[comparison predicateOperatorType]
                 caseInsensitive:((options&NSCaseInsensitivePredicateOption)!=0)
                        constant:constant
                   rhsExpression:rhs
                        bindings:bindings];
}

/* (SELECT COUNT(*) FROM <the rows the key path reaches> WHERE <they belong
   to this row> [AND <the subquery's own predicate>]) */
-(NSString *)_countSubqueryForKeyPath:(NSString *)keyPath
                               entity:(NSEntityDescription *)entity
                             variable:(NSString *)variable
                       innerPredicate:(NSPredicate *)innerPredicate
                             bindings:(NSMutableArray *)bindings {
   NSArray *segments=[keyPath componentsSeparatedByString:@"."];

   if([segments count]==0)
    return nil;

   NSMutableArray      *from=[NSMutableArray array];
   NSMutableArray      *where=[NSMutableArray array];
   NSEntityDescription *leafEntity=nil;
   NSString            *alias=[self _joinChainForSegments:segments
                                                   entity:entity
                                               outerTable:CDSQLOuterAlias
                                                   prefix:@"c"
                                                     from:from
                                                    where:where
                                               lastEntity:&leafEntity
                                            crossedToMany:NULL];

   if(alias==nil)
    return nil;

   if(innerPredicate!=nil){
    NSString *clause=[self _translateSubqueryPredicate:innerPredicate variable:variable entity:leafEntity alias:alias bindings:bindings];

    if(clause==nil)
     return nil;

    [where addObject:clause];
   }

   return [NSString stringWithFormat:@"(SELECT COUNT(*) FROM %@ WHERE %@)",
                                     [from componentsJoinedByString:@", "],
                                     [where componentsJoinedByString:@" AND "]];
}

/* Whether the to-ones a counted key path goes through are all set, as an
   EXISTS over the rows they reach; nil for one that goes through none, or
   that crosses a to-many on the way. */
-(NSString *)_ownerExistsForKeyPath:(NSString *)keyPath entity:(NSEntityDescription *)entity crossedToMany:(BOOL *)crossedToMany {
   NSArray *segments=[keyPath componentsSeparatedByString:@"."];

   *crossedToMany=NO;
   if([segments count]<2)
    return nil;

   NSMutableArray *from=[NSMutableArray array];
   NSMutableArray *where=[NSMutableArray array];

   if([self _joinChainForSegments:[segments subarrayWithRange:NSMakeRange(0,[segments count]-1)]
                           entity:entity
                       outerTable:CDSQLOuterAlias
                           prefix:@"o"
                             from:from
                            where:where
                       lastEntity:NULL
                    crossedToMany:crossedToMany]==nil || *crossedToMany)
    return nil;

   return [NSString stringWithFormat:@"EXISTS (SELECT 1 FROM %@ WHERE %@)",
                                     [from componentsJoinedByString:@", "],
                                     [where componentsJoinedByString:@" AND "]];
}

/* The left-hand side of a comparison, when it counts a relationship: the
   key path walked, and the subquery's variable and predicate when it came
   from SUBQUERY(...).  Answers NO when this is not a count at all. */
-(BOOL)_countedKeyPathOfExpression:(NSExpression *)expression
                           keyPath:(NSString **)keyPath
                          variable:(NSString **)variable
                         predicate:(NSPredicate **)predicate {
   *keyPath=nil; *variable=nil; *predicate=nil;

   if([expression expressionType]==NSKeyPathExpressionType){
    NSString *path=[expression keyPath];

    if(![path hasSuffix:@".@count"])
     return NO;

    *keyPath=[path substringToIndex:[path length]-[@".@count" length]];

    return YES;
   }

   /* The two framework's parsers build SUBQUERY(...).@count differently.
      Apple's makes a function expression - valueForKeyPath: with @count as
      its argument and the subquery as its operand - while gnustep-base
      makes a key path composition whose left is the subquery and whose
      right is the key path @count.  Both are asked for by duck typing, so
      neither framework has to publish anything the other does not. */
   if([expression expressionType]!=NSFunctionExpressionType){
    @try {
     NSExpression *left=[expression leftExpression];
     NSExpression *right=[expression rightExpression];

     if(left==nil || [left expressionType]!=NSSubqueryExpressionType)
      return NO;
     if(![[right keyPath] isEqualToString:@"@count"])
      return NO;

     NSExpression *collection=[left collection];

     if([collection expressionType]!=NSKeyPathExpressionType)
      return NO;

     *keyPath=[collection keyPath];
     *variable=[left variable];
     *predicate=[left predicate];
    } @catch(NSException *exception){
     return NO;
    }

    return (*keyPath!=nil);
   }

   @try {
    NSArray      *arguments=[expression arguments];
    NSExpression *operand=nil;

    if([arguments count]!=1)
     return NO;

    if([[expression function] isEqualToString:@"count:"]){
     operand=[arguments objectAtIndex:0];

     if([operand expressionType]==NSKeyPathExpressionType){
      *keyPath=[operand keyPath];

      return YES;
     }
    }
    else {
     if(![[expression function] isEqualToString:@"valueForKeyPath:"] || ![[[arguments objectAtIndex:0] description] isEqualToString:@"@count"])
      return NO;

     operand=[expression operand];
    }

    if(operand==nil || [operand expressionType]!=NSSubqueryExpressionType)
     return NO;

    NSExpression *collection=[operand collection];

    if([collection expressionType]!=NSKeyPathExpressionType)
     return NO;

    *keyPath=[collection keyPath];
    *variable=[operand variable];
    *predicate=[operand predicate];
   } @catch(NSException *exception){
    return NO;   /* a framework that does not publish these parts */
   }

   return (*keyPath!=nil);
}

/* The SQL of a distance expression over a point of the fetched entity's
   own rows - a composite with latitude and longitude elements - from the
   constant point of its arguments; the point's columns and the constant
   point into the rest.  nil when it does not translate. */
-(NSString *)_distanceSQLOf:(NSExpression *)expression entity:(NSEntityDescription *)entity
                   latitude:(NSString **)latitudeColumn longitude:(NSString **)longitudeColumn point:(double *)point {
   NSExpression *operand=[expression operand];
   NSArray      *arguments=[expression arguments];

   if([operand expressionType]!=NSKeyPathExpressionType || [arguments count]!=2 ||
      !isCompositeAttribute([propertiesForEntityChain(entity) objectForKey:[operand keyPath]]))
    return nil;

   NSDictionary *columnProperties=columnPropertiesForEntityChain(entity);
   NSString     *columns[2];
   NSUInteger    i;

   for(i=0;i<2;i++){
    NSExpression *argument=[arguments objectAtIndex:i];
    id            value=([argument expressionType]==NSConstantValueExpressionType)?resolvedConstantValue([argument constantValue]):nil;

    if(![value isKindOfClass:[NSNumber class]] || sqlDoubleLiteral([value doubleValue])==nil)
     return nil;
    point[i]=[value doubleValue];

    NSString               *key=[[operand keyPath] stringByAppendingString:(i==0)?@".latitude":@".longitude"];
    NSAttributeDescription *element=[columnProperties objectForKey:key];

    if(![element isKindOfClass:[NSAttributeDescription class]] ||
       ([element attributeType]!=NSDoubleAttributeType && [element attributeType]!=NSFloatAttributeType))
     return nil;
    columns[i]=[NSString stringWithFormat:@"%@.%@",CDSQLOuterAlias,quoted(columnOf(entity,key))];
   }

   if(latitudeColumn!=NULL)
    *latitudeColumn=columns[0];
   if(longitudeColumn!=NULL)
    *longitudeColumn=columns[1];
   return distanceSQL(columns[0],columns[1],point[0],point[1]);
}

/* A comparison of a distance, as a Double attribute's would be - nil, the
   distance of a point without one, compares as nil does - and, where it
   keeps only nearer rows, within the circle's bounding box. */
-(NSString *)_translateDistanceOf:(NSExpression *)lhs operator:(NSPredicateOperatorType)operator rhs:(NSExpression *)rhs entity:(NSEntityDescription *)entity bindings:(NSMutableArray *)bindings {
   NSString *latitudeColumn=nil,*longitudeColumn=nil;
   double    point[2];
   NSString *distance=[self _distanceSQLOf:lhs entity:entity latitude:&latitudeColumn longitude:&longitudeColumn point:point];
   BOOL      rhsIsCollection=(operator==NSInPredicateOperatorType || operator==NSBetweenPredicateOperatorType);

   if(distance==nil || (!rhsIsCollection && [rhs expressionType]!=NSConstantValueExpressionType))
    return nil;

   id constant=rhsIsCollection?nil:resolvedConstantValue([rhs constantValue]);

   if(constant==[NSNull null])
    constant=nil;
   if([constant isKindOfClass:[NSExpression class]])
    return nil;

   NSString *clause=[self _clauseForColumn:distance attribute:distanceAttribute() operator:operator caseInsensitive:NO
                                  constant:constant rhsExpression:rhs bindings:bindings];

   if(clause==nil)
    return nil;
   /* Apple's nil distance differs from every number. */
   if(operator==NSNotEqualToPredicateOperatorType && constant!=nil)
    clause=[NSString stringWithFormat:@"(%@ IS NULL OR %@)",distance,clause];

   id radius=nil;

   if(operator==NSLessThanPredicateOperatorType || operator==NSLessThanOrEqualToPredicateOperatorType)
    radius=constant;
   else if(operator==NSBetweenPredicateOperatorType && [rhs expressionType]==NSConstantValueExpressionType){
    id bounds=resolvedConstantValue([rhs constantValue]);

    if([bounds isKindOfClass:[NSArray class]] && [bounds count]==2)
     radius=[bounds objectAtIndex:1];
    if([radius isKindOfClass:[NSExpression class]])
     radius=resolvedConstantValue([(NSExpression *)radius constantValue]);
   }

   NSString *box=[radius isKindOfClass:[NSNumber class]]?distanceBoundingBox(latitudeColumn,longitudeColumn,point[0],point[1],[radius doubleValue]):nil;

   return (box!=nil)?[NSString stringWithFormat:@"(%@ AND %@)",box,clause]:clause;
}

-(NSString *)_translateComparisonPredicate:(NSComparisonPredicate *)comparison entity:(NSEntityDescription *)entity bindings:(NSMutableArray *)bindings {
   NSComparisonPredicateModifier modifier=[comparison comparisonPredicateModifier];

   if(modifier!=NSDirectPredicateModifier &&
      modifier!=NSAnyPredicateModifier &&
      modifier!=NSAllPredicateModifier)
    return nil;

   NSComparisonPredicateOptions options=[comparison options];

   /* Only exact and [c] matches translate exactly; diacritic- or
      locale-sensitive matching happens in memory. */
   if((options&~NSCaseInsensitivePredicateOption)!=0)
    return nil;

   BOOL caseInsensitive=(options&NSCaseInsensitivePredicateOption)!=0;

   NSExpression           *lhs=[comparison leftExpression];
   NSExpression           *rhs=[comparison rightExpression];
   NSPredicateOperatorType operator=[comparison predicateOperatorType];

   /* Membership of an array of values: 'a' IN tags, and tags CONTAINS
      'a', which for an array is the same question (and which ignores
      [c], so that is left to memory). */
   if(modifier==NSDirectPredicateModifier && !caseInsensitive &&
      ((operator==NSInPredicateOperatorType && [lhs expressionType]==NSConstantValueExpressionType && [rhs expressionType]==NSKeyPathExpressionType) ||
       (operator==NSContainsPredicateOperatorType && [lhs expressionType]==NSKeyPathExpressionType && [rhs expressionType]==NSConstantValueExpressionType))){
    NSExpression          *keyPath=(operator==NSInPredicateOperatorType)?rhs:lhs;
    NSExpression          *member=(operator==NSInPredicateOperatorType)?lhs:rhs;
    NSPropertyDescription *property=[propertiesForEntityChain(entity) objectForKey:[keyPath keyPath]];
    id                     constant=resolvedConstantValue([member constantValue]);

    if(arrayElementType(property)!=NSUndefinedAttributeType){
     if(constant==nil || constant==[NSNull null] || [constant isKindOfClass:[NSExpression class]])
      return nil;

     return [self _clauseForArrayColumn:[NSString stringWithFormat:@"%@.%@",CDSQLOuterAlias,quoted(columnOfProperty(property))]
                            elementType:arrayElementType(property)
                               modifier:NSAnyPredicateModifier
                               operator:NSEqualToPredicateOperatorType
                        caseInsensitive:NO
                               constant:constant
                          rhsExpression:member
                               bindings:bindings];
    }
   }

   NSString    *countedKeyPath=nil;
   NSString    *countVariable=nil;
   NSPredicate *countPredicate=nil;

   /* Normalize to <keypath> <operator> <constant>, flipping the operator
      when the predicate was written the other way around. */
   if([lhs expressionType]==NSConstantValueExpressionType &&
      ([rhs expressionType]==NSKeyPathExpressionType || isDistanceExpression(rhs) ||
       [self _countedKeyPathOfExpression:rhs keyPath:&countedKeyPath variable:&countVariable predicate:&countPredicate])){
    NSExpression *swap=lhs; lhs=rhs; rhs=swap;

    switch(operator){
     case NSLessThanPredicateOperatorType:            operator=NSGreaterThanPredicateOperatorType; break;
     case NSLessThanOrEqualToPredicateOperatorType:   operator=NSGreaterThanOrEqualToPredicateOperatorType; break;
     case NSGreaterThanPredicateOperatorType:         operator=NSLessThanPredicateOperatorType; break;
     case NSGreaterThanOrEqualToPredicateOperatorType:operator=NSLessThanOrEqualToPredicateOperatorType; break;
     case NSEqualToPredicateOperatorType:
     case NSNotEqualToPredicateOperatorType:
      break;
     default:
      return nil;
    }
   }

   /* SELF == <object> / SELF IN <objects>: the row's own primary key.
      -[NSBatchDeleteRequest initWithObjectIDs:] exposes its ID list as
      exactly this predicate on its fetch request, so translating it here is
      what lets an ID-based batch delete work without reaching for the
      framework's private accessor.  An ID this store cannot resolve (a
      temporary one, or one belonging to another store) matches no row, so
      it is dropped from the list rather than making the whole predicate
      untranslatable. */
   /* A count of related rows, compared against a number. */
   {
    if([self _countedKeyPathOfExpression:lhs keyPath:&countedKeyPath variable:&countVariable predicate:&countPredicate]){
     id count=resolvedConstantValue([rhs constantValue]);

     if([rhs expressionType]!=NSConstantValueExpressionType || ![count isKindOfClass:[NSNumber class]])
      return nil;

     /* One that is not whole is not cut short: a count is less than 1.5
        when it is 1. */
     NSString *number=([count doubleValue]==(double)[count longLongValue])?[NSString stringWithFormat:@"%lld",[count longLongValue]]:sqlDoubleLiteral([count doubleValue]);

     if(number==nil)
      return nil;

     NSString *operatorSQL=nil;

     switch(operator){
      case NSEqualToPredicateOperatorType:              operatorSQL=@"="; break;
      case NSNotEqualToPredicateOperatorType:           operatorSQL=@"<>"; break;
      case NSLessThanPredicateOperatorType:             operatorSQL=@"<"; break;
      case NSLessThanOrEqualToPredicateOperatorType:    operatorSQL=@"<="; break;
      case NSGreaterThanPredicateOperatorType:          operatorSQL=@">"; break;
      case NSGreaterThanOrEqualToPredicateOperatorType: operatorSQL=@">="; break;
      default:                                          return nil;
     }

     NSUInteger  mark=[bindings count];
     NSString   *subquery=nil;

     /* An array of values counts its elements.  Its count is nil when it
        has none at all, which only != holds for. */
     NSPropertyDescription *counted=[propertiesForEntityChain(entity) objectForKey:countedKeyPath];

     if(arrayElementType(counted)!=NSUndefinedAttributeType){
      subquery=[self _countOfArrayColumn:[NSString stringWithFormat:@"%@.%@",CDSQLOuterAlias,quoted(columnOfProperty(counted))]
                             elementType:arrayElementType(counted)
                                variable:countVariable
                          innerPredicate:countPredicate
                                bindings:bindings];

      if(subquery==nil){
       while([bindings count]>mark)
        [bindings removeLastObject];
       return nil;
      }
      if(operator==NSNotEqualToPredicateOperatorType)
       return [NSString stringWithFormat:@"COALESCE(%@ <> %@, TRUE)",subquery,number];
      return [NSString stringWithFormat:@"%@ %@ %@",subquery,operatorSQL,number];
     }

     /* count: of a key path that crosses a to-many on the way counts the
        collections it finds, not the rows in them. */
     BOOL      crossedToMany=NO;
     NSString *ownerExists=[self _ownerExistsForKeyPath:countedKeyPath entity:entity crossedToMany:&crossedToMany];

     if(crossedToMany && [lhs expressionType]==NSFunctionExpressionType && [[lhs function] isEqualToString:@"count:"])
      return nil;

     subquery=[self _countSubqueryForKeyPath:countedKeyPath entity:entity variable:countVariable innerPredicate:countPredicate bindings:bindings];

     if(subquery==nil){
      while([bindings count]>mark)
       [bindings removeLastObject];
      return nil;
     }

     /* The count is a number of this store's own making, not user text. */
     NSString *clause=[NSString stringWithFormat:@"%@ %@ %@",subquery,operatorSQL,number];

     if(ownerExists==nil)
      return clause;

     /* Reached through a to-one that is not set, the count is nil, which
        no number but != holds for. */
     if(operator==NSNotEqualToPredicateOperatorType)
      return [NSString stringWithFormat:@"(NOT %@ OR %@)",ownerExists,clause];

     return [NSString stringWithFormat:@"(%@ AND %@)",ownerExists,clause];
    }
   }

   if(expressionIsSelf(lhs)){
    NSMutableArray *keys=[NSMutableArray array];

    if(operator==NSInPredicateOperatorType){
     NSArray *elements=constantCollectionFromExpression(rhs);

     if(elements==nil)
      return nil;

     for(id element in elements){
      NSNumber *primaryKey=[self _primaryKeyForRelationshipConstant:element];

      if(primaryKey!=nil)
       [keys addObject:[primaryKey description]];
     }
    }
    else if(operator==NSEqualToPredicateOperatorType || operator==NSNotEqualToPredicateOperatorType){
     NSNumber *primaryKey=[self _primaryKeyForRelationshipConstant:resolvedConstantValue([rhs constantValue])];

     if(primaryKey!=nil)
      [keys addObject:[primaryKey description]];
    }
    else
     return nil;

    BOOL negated=(operator==NSNotEqualToPredicateOperatorType);

    if([keys count]==0)
     return negated?@"TRUE":@"FALSE";
    if([keys count]>CDSQLStoreMaxInListLiterals)
     return nil;

    /* The list holds primary keys this store handed out, not user text. */
    return [NSString stringWithFormat:@"%@.\"Z_PK\" %@ (%@)",CDSQLOuterAlias,negated?@"NOT IN":@"IN",[keys componentsJoinedByString:@", "]];
   }

   if(isDistanceExpression(lhs))
    return (modifier==NSDirectPredicateModifier && !caseInsensitive)?[self _translateDistanceOf:lhs operator:operator rhs:rhs entity:entity bindings:bindings]:nil;

   if([lhs expressionType]!=NSKeyPathExpressionType)
    return nil;

   BOOL rhsIsCollection=(operator==NSInPredicateOperatorType || operator==NSBetweenPredicateOperatorType);

   if(!rhsIsCollection && [rhs expressionType]!=NSConstantValueExpressionType)
    return nil;

   NSString *keyPath=[lhs keyPath];
   id        constant=rhsIsCollection?nil:resolvedConstantValue([rhs constantValue]);

   if(constant==[NSNull null])
    constant=nil;
   if([constant isKindOfClass:[NSExpression class]])
    return nil;

   /* A key path that crosses relationships becomes an EXISTS subquery over
      the tables it walks through; one that names an element of a composite
      of the fetched entity is a column of its own row. */
   NSArray    *segments=[keyPath componentsSeparatedByString:@"."];
   NSUInteger  hops=relationshipHopsOfKeyPath(entity,segments);

   if(hops>0){
    NSMutableArray      *from=[NSMutableArray array];
    NSMutableArray      *where=[NSMutableArray array];
    NSEntityDescription *leafEntity=nil;
    BOOL                 crossedToMany=NO;
    NSString            *leafName=[[segments subarrayWithRange:NSMakeRange(hops,[segments count]-hops)] componentsJoinedByString:@"."];
    NSString            *alias=[self _joinChainForSegments:[segments subarrayWithRange:NSMakeRange(0,hops)]
                                                    entity:entity
                                                outerTable:CDSQLOuterAlias
                                                    prefix:@"j"
                                                      from:from
                                                     where:where
                                                lastEntity:&leafEntity
                                             crossedToMany:&crossedToMany];

    if(alias==nil)
     return nil;

    /* ANY/ALL say what a to-many crossing means; without one, a path
       through a to-many has no single answer, so it is left to the
       in-memory fallback. */
    if(crossedToMany && modifier==NSDirectPredicateModifier)
     return nil;
    if(!crossedToMany && modifier!=NSDirectPredicateModifier)
     return nil;

    NSPropertyDescription *leaf=[columnPropertiesForEntityChain(leafEntity) objectForKey:leafName];

    if(![leaf isKindOfClass:[NSAttributeDescription class]])
     return nil;

    NSString *clause=[self _clauseForColumn:[NSString stringWithFormat:@"%@.%@",alias,quoted(columnOf(leafEntity,leafName))]
                                  attribute:(NSAttributeDescription *)leaf
                                   operator:operator
                            caseInsensitive:caseInsensitive
                                   constant:constant
                              rhsExpression:rhs
                                   bindings:bindings];

    if(clause==nil)
     return nil;

    /* ALL is "none fails it", which has to be written so that a NULL
       comparison counts as a failure rather than as unknown. */
    if(modifier==NSAllPredicateModifier)
     [where addObject:[NSString stringWithFormat:@"(%@) IS NOT TRUE",clause]];
    else
     [where addObject:clause];

    return [NSString stringWithFormat:@"%@EXISTS (SELECT 1 FROM %@ WHERE %@)",
                                      (modifier==NSAllPredicateModifier)?@"NOT ":@"",
                                      [from componentsJoinedByString:@", "],
                                      [where componentsJoinedByString:@" AND "]];
   }

   /* A composite compared whole has no column: it is left to memory. */
   if(isCompositeAttribute([propertiesForEntityChain(entity) objectForKey:keyPath]))
    return nil;

   NSPropertyDescription *property=[columnPropertiesForEntityChain(entity) objectForKey:keyPath];

   if(modifier!=NSDirectPredicateModifier){
    if(arrayElementType(property)==NSUndefinedAttributeType)
     return nil;

    return [self _clauseForArrayColumn:[NSString stringWithFormat:@"%@.%@",CDSQLOuterAlias,quoted(columnOf(entity,keyPath))]
                           elementType:arrayElementType(property)
                              modifier:modifier
                              operator:operator
                       caseInsensitive:caseInsensitive
                              constant:constant
                         rhsExpression:rhs
                              bindings:bindings];
   }

   NSString *column=[NSString stringWithFormat:@"%@.%@",CDSQLOuterAlias,quoted((property!=nil)?columnOf(entity,keyPath):columnNameForProperty(keyPath))];

   /* To-one relationships compare against the destination row's Z_PK. */
   if([property isKindOfClass:[NSRelationshipDescription class]]){
    NSRelationshipDescription *relationship=(NSRelationshipDescription *)property;

    if([relationship isToMany])
     return nil;
    if(operator!=NSEqualToPredicateOperatorType && operator!=NSNotEqualToPredicateOperatorType)
     return nil;

    if(constant==nil)
     return [NSString stringWithFormat:@"%@ IS %@NULL",column,(operator==NSEqualToPredicateOperatorType)?@"":@"NOT "];

    NSNumber *primaryKey=[self _primaryKeyForRelationshipConstant:constant];

    if(primaryKey==nil)
     return nil;

    NSString *placeholder=placeholderForBinding(bindings,relationship,primaryKey);

    return [NSString stringWithFormat:@"%@ %@ %@",column,(operator==NSEqualToPredicateOperatorType)?@"=":@"<>",placeholder];
   }

   if(![property isKindOfClass:[NSAttributeDescription class]])
    return nil;

   return [self _clauseForColumn:column
                       attribute:(NSAttributeDescription *)property
                        operator:operator
                 caseInsensitive:caseInsensitive
                        constant:constant
                   rhsExpression:rhs
                        bindings:bindings];
}

/* Translates what can be translated, and hands back the rest.
 
   The interesting case is AND: a predicate like "name == 'Ada' AND picture
   != nil" used to translate as nothing at all, because one conjunct could
   not be expressed in SQL - so the fetch read every row of the table and
   filtered in memory.  Each conjunct is now translated on its own, the ones
   that succeed go into the WHERE clause, and only the remainder is
   evaluated in memory, over the rows that survived it.
 
   OR and NOT cannot be split that way: dropping a disjunct would narrow the
   result, and dropping part of a negation would widen it.  Either the whole
   thing translates or none of it does.
 
   `residual` is the part that did not translate, and nil when everything
   did. */
-(NSString *)_translatePredicate:(NSPredicate *)predicate
                          entity:(NSEntityDescription *)entity
                        bindings:(NSMutableArray *)bindings
                        residual:(NSPredicate **)residual {
   if(residual!=NULL)
    *residual=nil;

   if([predicate isKindOfClass:[NSCompoundPredicate class]]){
    NSCompoundPredicate *compound=(NSCompoundPredicate *)predicate;
    NSArray             *subpredicates=[compound subpredicates];

    if([compound compoundPredicateType]==NSAndPredicateType){
     NSMutableArray *clauses=[NSMutableArray array];
     NSMutableArray *residuals=[NSMutableArray array];

     for(NSPredicate *subpredicate in subpredicates){
      NSUInteger   mark=[bindings count];
      NSPredicate *subresidual=nil;
      NSString    *clause=[self _translatePredicate:subpredicate entity:entity bindings:bindings residual:&subresidual];

      if(clause!=nil)
       [clauses addObject:clause];
      if(subresidual!=nil){
       /* A conjunct that translated only in part contributes its
          translated half to the clause and its remainder here; one that
          translated not at all leaves no bindings behind. */
       if(clause==nil)
        while([bindings count]>mark)
         [bindings removeLastObject];
       [residuals addObject:subresidual];
      }
     }

     if([residuals count]>0 && residual!=NULL)
      *residual=([residuals count]==1)
          ?[residuals objectAtIndex:0]
          :[NSCompoundPredicate andPredicateWithSubpredicates:residuals];

     if([clauses count]==0)
      return nil;

     return [NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" AND "]];
    }

    /* OR and NOT: all of it, or none of it. */
    NSUInteger      mark=[bindings count];
    NSMutableArray *clauses=[NSMutableArray array];

    for(NSPredicate *subpredicate in subpredicates){
     NSPredicate *subresidual=nil;
     NSString    *clause=[self _translatePredicate:subpredicate entity:entity bindings:bindings residual:&subresidual];

     if(clause==nil || subresidual!=nil){
      while([bindings count]>mark)
       [bindings removeLastObject];
      if(residual!=NULL)
       *residual=predicate;
      return nil;
     }

     [clauses addObject:clause];
    }

    switch([compound compoundPredicateType]){
     case NSNotPredicateType:
      if([clauses count]!=1){
       if(residual!=NULL)
        *residual=predicate;
       return nil;
      }
      return [NSString stringWithFormat:@"NOT (%@)",[clauses objectAtIndex:0]];
     case NSOrPredicateType:
      if([clauses count]==0)
       return @"FALSE";
      return [NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" OR "]];
     default:
      if(residual!=NULL)
       *residual=predicate;
      return nil;
    }
   }

   if([predicate isKindOfClass:[NSComparisonPredicate class]]){
    NSUInteger  mark=[bindings count];
    NSString   *clause=[self _translateComparisonPredicate:(NSComparisonPredicate *)predicate entity:entity bindings:bindings];

    if(clause==nil){
     while([bindings count]>mark)
      [bindings removeLastObject];
     if(residual!=NULL)
      *residual=predicate;
    }

    return clause;
   }

   if([predicate isEqual:[NSPredicate predicateWithValue:YES]])
    return @"TRUE";
   if([predicate isEqual:[NSPredicate predicateWithValue:NO]])
    return @"FALSE";

   if(residual!=NULL)
    *residual=predicate;

   return nil;
}

/* The all-or-nothing form, for callers that cannot use a residual. */
-(NSString *)_translatePredicate:(NSPredicate *)predicate entity:(NSEntityDescription *)entity bindings:(NSMutableArray *)bindings {
   NSUInteger   mark=[bindings count];
   NSPredicate *residual=nil;
   NSString    *clause=[self _translatePredicate:predicate entity:entity bindings:bindings residual:&residual];

   if(residual==nil)
    return clause;

   while([bindings count]>mark)
    [bindings removeLastObject];

   return nil;
}

/* ORDER BY terms, and the joins they need.
 
   A sort key that lives in another table - "employer.name" - is reached by
   joining that table in, LEFT so that a row with no related row still
   sorts (as it does in memory, where the missing value is nil).  Only
   to-one hops can be joined this way: "employees.name" has no single value
   to sort by, and Core Data does not define one, so it is left to the
   in-memory sort.
 
   Answers nil when a descriptor cannot be expressed, in which case the
   caller sorts in memory. */
-(NSString *)_translateSortDescriptors:(NSArray *)sortDescriptors
                                entity:(NSEntityDescription *)entity
                                 joins:(NSMutableArray *)joins
                              joinedBy:(NSMutableDictionary *)aliasesByKeyPath {
   NSMutableArray *terms=[NSMutableArray array];

   for(NSSortDescriptor *descriptor in sortDescriptors){
    NSString *key=[descriptor key];

    if(key==nil)
     return nil;

    NSEntityDescription *leafEntity=entity;
    NSString            *qualifier=CDSQLOuterAlias;
    NSString            *leafKey=key;

    if([key rangeOfString:@"."].location!=NSNotFound){
     NSArray    *segments=[key componentsSeparatedByString:@"."];
     NSString   *walked=nil;
     NSUInteger  hops=relationshipHopsOfKeyPath(entity,segments);

     /* What the path names after its relationships: a property, or an
        element of a composite by its path. */
     leafKey=[[segments subarrayWithRange:NSMakeRange(hops,[segments count]-hops)] componentsJoinedByString:@"."];

     /* One LEFT JOIN per hop, reused when two descriptors walk the same
        path. */
     for(NSUInteger i=0;i<hops;i++){
      NSString                  *segment=[segments objectAtIndex:i];
      NSRelationshipDescription *relationship=[propertiesForEntityChain(leafEntity) objectForKey:segment];

      if(![relationship isKindOfClass:[NSRelationshipDescription class]] || [relationship isToMany])
       return nil;

      walked=(walked==nil)?segment:[walked stringByAppendingFormat:@".%@",segment];

      NSString *existing=[aliasesByKeyPath objectForKey:walked];

      if(existing==nil){
       NSString *alias=[NSString stringWithFormat:@"s%lu",(unsigned long)[aliasesByKeyPath count]];

       [joins addObject:[NSString stringWithFormat:@"LEFT JOIN %@ %@ ON %@.\"Z_PK\" = %@.%@",
                                                   quoted(tableNameForEntity([relationship destinationEntity])),alias,
                                                   alias,qualifier,quoted(columnOfProperty(relationship))]];
       [aliasesByKeyPath setObject:alias forKey:walked];
       existing=alias;
      }

      qualifier=existing;
      leafEntity=[relationship destinationEntity];
     }
    }

    NSPropertyDescription *property=[columnPropertiesForEntityChain(leafEntity) objectForKey:leafKey];

    if(![property isKindOfClass:[NSAttributeDescription class]] || !attributeComparesExactlyInSQL((NSAttributeDescription *)property))
     return nil;

    SEL       selector=[descriptor selector];
    NSString *selectorName=(selector!=NULL)?NSStringFromSelector(selector):nil;
    NSString *term=[NSString stringWithFormat:@"%@.%@",qualifier,quoted(columnOf(leafEntity,leafKey))];

    if(selectorName!=nil && [selectorName isEqualToString:@"caseInsensitiveCompare:"]){
     if([(NSAttributeDescription *)property attributeType]!=NSStringAttributeType)
      return nil;
     term=[NSString stringWithFormat:@"LOWER(%@)",term];
    }
    else if(selectorName!=nil && ![selectorName isEqualToString:@"compare:"])
     return nil;

    /* Both orderings are code-point orderings, as Core Data's SQLite
       store's are (not as -compare: orders in memory). */
    term=[self codePointOrderedColumn:term isText:([(NSAttributeDescription *)property attributeType]==NSStringAttributeType)];

    [terms addObject:[self _orderTerm:term ascending:[descriptor ascending]]];
   }

   return [terms componentsJoinedByString:@", "];
}

/* An ORDER BY term, nothing sorting as Core Data's SQLite store sorts it:
   less than any value. */
-(NSString *)_orderTerm:(NSString *)term ascending:(BOOL)ascending {
   NSString *nulls=[self respondsToSelector:@selector(nullsOrderingForAscending:)]
                   ?[self nullsOrderingForAscending:ascending]:@"";

   return [NSString stringWithFormat:@"%@ %@%@",term,ascending?@"ASC":@"DESC",nulls?:@""];
}

/* ------------------------------------------------------------------ */
#pragma mark - Projections and aggregates
/* ------------------------------------------------------------------ */

/* An NSExpressionDescription asks for something computed: max:, sum: and
   friends over a key path.  Answers the SQL, or nil when this is not a
   shape the store can express. */
-(NSString *)_aggregateSQLForExpressionDescription:(NSExpressionDescription *)description
                                            entity:(NSEntityDescription *)entity
                                             query:(CDSQLQuery *)query
                                             joins:(NSMutableDictionary *)joinState {
   return [self _aggregateSQLForExpression:[description expression] entity:entity query:query joins:joinState];
}

/* The table an aggregate's key path reaches, joined into the outer query.

   An aggregate over a related entity - sum:(employees.salary) - reads a
   column of the far table, so the far table has to be in the query.  It is
   joined with LEFT JOIN, so that an outer row with no related rows still
   produces one (a count of nought rather than no row at all), and the joins
   are cached by prefix, so several aggregates over the same relationship
   share one.

   Crossing a to-many multiplies the outer rows.  That is exactly right for
   an aggregate over those rows and exactly wrong for anything counted
   alongside it: COUNT of the outer entity would count the pairs.  So the
   state carries the one to-many prefix a query is allowed, and a second
   different one - or a local aggregate mixed in with one - declines the
   whole projection and leaves the work to the framework, which is slower
   and right.

   `joinState` holds "aliases" (key path prefix -> table alias), "toMany"
   (the prefix at which the one permitted to-many was crossed) and "local"
   (whether an aggregate over the fetched entity's own columns was seen). */
-(NSString *)_joinedAliasForSegments:(NSArray *)segments
                              entity:(NSEntityDescription *)entity
                               query:(CDSQLQuery *)query
                               joins:(NSMutableDictionary *)joinState
                          lastEntity:(NSEntityDescription **)lastEntity {
   NSMutableDictionary *aliases=[joinState objectForKey:@"aliases"];
   NSEntityDescription *current=entity;
   NSString            *currentAlias=CDSQLOuterAlias;
   NSMutableArray      *walked=[NSMutableArray array];

   for(NSString *segment in segments){
    NSRelationshipDescription *relationship=[propertiesForEntityChain(current) objectForKey:segment];

    if(![relationship isKindOfClass:[NSRelationshipDescription class]])
     return nil;

    NSEntityDescription *destination=[relationship destinationEntity];

    [walked addObject:segment];

    NSString *prefix=[walked componentsJoinedByString:@"."];
    NSString *cached=[aliases objectForKey:prefix];

    if([relationship isToMany]){
     NSString *permitted=[joinState objectForKey:@"toMany"];

     if(permitted!=nil && ![permitted isEqualToString:prefix])
      return nil;   /* two independent to-many joins would multiply each other */
     if([[joinState objectForKey:@"local"] boolValue])
      return nil;   /* an aggregate over the outer rows would count the pairs */

     [joinState setObject:prefix forKey:@"toMany"];
    }

    if(cached!=nil){
     currentAlias=cached;
     current=destination;
     continue;
    }

    NSString *alias=[query nextAliasWithPrefix:@"a"];

    if(![relationship isToMany]){
     /* The foreign key is on this side, pointing at the destination row. */
     [query addJoin:[NSString stringWithFormat:@"LEFT JOIN %@ %@ ON %@.\"Z_PK\" = %@.%@",
                     quoted(tableNameForEntity(destination)),alias,
                     alias,currentAlias,quoted(columnOfProperty(relationship))]];
    }
    else if(relationshipUsesJoinTable(relationship)){
     NSDictionary *join=[self _joinSpecForRelationship:relationship];
     NSString     *joinAlias=[query nextAliasWithPrefix:@"a"];

     [query addJoin:[NSString stringWithFormat:@"LEFT JOIN %@ %@ ON %@.%@ = %@.\"Z_PK\"",
                     quoted([join objectForKey:@"table"]),joinAlias,
                     joinAlias,quoted([join objectForKey:@"ownerColumn"]),currentAlias]];
     [query addJoin:[NSString stringWithFormat:@"LEFT JOIN %@ %@ ON %@.\"Z_PK\" = %@.%@",
                     quoted(tableNameForEntity(destination)),alias,
                     alias,joinAlias,quoted([join objectForKey:@"destinationColumn"])]];
    }
    else {
     /* The foreign key lives on the destination's row. */
     NSRelationshipDescription *inverse=[relationship inverseRelationship];

     if(inverse==nil)
      return nil;

     [query addJoin:[NSString stringWithFormat:@"LEFT JOIN %@ %@ ON %@.%@ = %@.\"Z_PK\"%@",
                     quoted(tableNameForEntity(destination)),alias,
                     alias,quoted(columnOfProperty(inverse)),currentAlias,
                     [self _andOnlyRowsOfEntity:destination column:[NSString stringWithFormat:@"%@.\"Z_ENT\"",alias]]]];
    }

    [aliases setObject:alias forKey:prefix];
    currentAlias=alias;
    current=destination;
   }

   if(lastEntity!=NULL)
    *lastEntity=current;

   return currentAlias;
}

-(NSString *)_aggregateSQLForExpression:(NSExpression *)expression
                                 entity:(NSEntityDescription *)entity
                                  query:(CDSQLQuery *)query
                                  joins:(NSMutableDictionary *)joinState {
   if([expression expressionType]!=NSFunctionExpressionType)
    return nil;

   NSString *function=nil;
   NSArray  *arguments=nil;

   @try {
    function=[expression function];
    arguments=[expression arguments];
   } @catch(NSException *exception){
    return nil;
   }

   NSDictionary *aggregates=[NSDictionary dictionaryWithObjectsAndKeys:
       @"COUNT",@"count:",
       @"SUM",@"sum:",
       @"MIN",@"min:",
       @"MAX",@"max:",
       @"AVG",@"average:",
       nil];
   NSString     *aggregate=[aggregates objectForKey:function];

   if(aggregate==nil || [arguments count]!=1)
    return nil;

   NSExpression *argument=[arguments objectAtIndex:0];

   if([argument expressionType]!=NSKeyPathExpressionType)
    return nil;

   NSArray             *segments=[[argument keyPath] componentsSeparatedByString:@"."];
   NSString            *last=[segments lastObject];
   NSEntityDescription *owner=entity;
   NSString            *alias=CDSQLOuterAlias;

   /* Everything but the last segment names relationships to walk; the last
      is what is aggregated. */
   if([segments count]>1){
    if(query==nil)
     return nil;

    alias=[self _joinedAliasForSegments:[segments subarrayWithRange:NSMakeRange(0,[segments count]-1)]
                                 entity:entity
                                  query:query
                                  joins:joinState
                             lastEntity:&owner];

    if(alias==nil)
     return nil;
   }

   NSPropertyDescription *property=[propertiesForEntityChain(owner) objectForKey:last];

   /* Counting a relationship itself - count:(employees) - counts the rows
      it reaches, so it is the relationship that is joined and its primary
      key that is counted. */
   if([property isKindOfClass:[NSRelationshipDescription class]]){
    if(query==nil)
     return nil;

    NSString *joined=[self _joinedAliasForSegments:[NSArray arrayWithObject:last]
                                            entity:owner
                                             query:query
                                             joins:joinState
                                        lastEntity:NULL];

    if(joined==nil)
     return nil;

    return [NSString stringWithFormat:@"%@(%@.\"Z_PK\")",aggregate,joined];
   }

   if(!attributeHasColumn(property))
    return nil;

   if([segments count]==1){
    /* An aggregate over the fetched entity's own rows cannot be counted
       alongside one that multiplies them. */
    if([joinState objectForKey:@"toMany"]!=nil)
     return nil;

    [joinState setObject:[NSNumber numberWithBool:YES] forKey:@"local"];
   }

   return [NSString stringWithFormat:@"%@(%@.%@)",aggregate,alias,quoted(columnOfProperty(property))];
}

/* A predicate over the select list rather than over columns: a HAVING
   clause names the things the query selects - a grouped attribute, or an
   aggregate by the name its expression description carries - so each key
   path is looked up there. */
-(NSString *)_translateProjectedPredicate:(NSPredicate *)predicate
                              expressions:(NSDictionary *)expressionsByName
                                   entity:(NSEntityDescription *)entity
                                    query:(CDSQLQuery *)query
                                    joins:(NSMutableDictionary *)joinState
                                 bindings:(NSMutableArray *)bindings {
   if([predicate isKindOfClass:[NSCompoundPredicate class]]){
    NSCompoundPredicate *compound=(NSCompoundPredicate *)predicate;
    NSMutableArray      *clauses=[NSMutableArray array];

    for(NSPredicate *subpredicate in [compound subpredicates]){
     NSString *clause=[self _translateProjectedPredicate:subpredicate expressions:expressionsByName entity:entity query:query joins:joinState bindings:bindings];

     if(clause==nil)
      return nil;

     [clauses addObject:clause];
    }

    switch([compound compoundPredicateType]){
     case NSNotPredicateType:
      return ([clauses count]==1)?[NSString stringWithFormat:@"NOT (%@)",[clauses objectAtIndex:0]]:nil;
     case NSAndPredicateType:
      return [NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" AND "]];
     case NSOrPredicateType:
      return [NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" OR "]];
     default:
      return nil;
    }
   }

   if(![predicate isKindOfClass:[NSComparisonPredicate class]])
    return nil;

   NSComparisonPredicate *comparison=(NSComparisonPredicate *)predicate;
   NSExpression          *lhs=[comparison leftExpression];
   NSExpression          *rhs=[comparison rightExpression];

   if([comparison comparisonPredicateModifier]!=NSDirectPredicateModifier)
    return nil;
   if([rhs expressionType]!=NSConstantValueExpressionType)
    return nil;

   /* Either spelling: the name the request gave a selected expression, or
      the aggregate written out - count:(name) > 1, which is the form
      Apple's own documentation uses and the one this framework's in-memory
      grouping expects. */
   NSString *expression=nil;

   if([lhs expressionType]==NSKeyPathExpressionType)
    expression=[expressionsByName objectForKey:[lhs keyPath]];
   else if([lhs expressionType]==NSFunctionExpressionType)
    expression=[self _aggregateSQLForExpression:lhs entity:entity query:query joins:joinState];

   if(expression==nil)
    return nil;

   NSString *operatorSQL=nil;

   switch([comparison predicateOperatorType]){
    case NSEqualToPredicateOperatorType:              operatorSQL=@"="; break;
    case NSNotEqualToPredicateOperatorType:           operatorSQL=@"<>"; break;
    case NSLessThanPredicateOperatorType:             operatorSQL=@"<"; break;
    case NSLessThanOrEqualToPredicateOperatorType:    operatorSQL=@"<="; break;
    case NSGreaterThanPredicateOperatorType:          operatorSQL=@">"; break;
    case NSGreaterThanOrEqualToPredicateOperatorType: operatorSQL=@">="; break;
    default:                                          return nil;
   }

   id constant=resolvedConstantValue([rhs constantValue]);

   if([constant isKindOfClass:[NSNumber class]])
    return [NSString stringWithFormat:@"%@ %@ %@",expression,operatorSQL,[constant description]];

   if([constant isKindOfClass:[NSString class]]){
    [bindings addObject:constant];

    return [NSString stringWithFormat:@"%@ %@ $%lu",expression,operatorSQL,(unsigned long)[bindings count]];
   }

   return nil;
}

/* ORDER BY over the select list, which is what a grouped query can sort
   by: the grouped columns and the aggregates, under the names the request
   gave them. */
-(NSString *)_translateProjectedSortDescriptors:(NSArray *)sortDescriptors expressions:(NSDictionary *)expressionsByName {
   NSMutableArray *terms=[NSMutableArray array];

   for(NSSortDescriptor *descriptor in sortDescriptors){
    NSString *expression=[expressionsByName objectForKey:[descriptor key]];

    if(expression==nil)
     return nil;

    SEL       selector=[descriptor selector];
    NSString *selectorName=(selector!=NULL)?NSStringFromSelector(selector):nil;

    if(selectorName!=nil && ![selectorName isEqualToString:@"compare:"])
     return nil;

    [terms addObject:[self _orderTerm:expression ascending:[descriptor ascending]]];
   }

   return [terms componentsJoinedByString:@", "];
}

/* The dictionary-shaped result, read as columns rather than objects.
 
   This is the one result type where materializing managed objects is pure
   waste: the caller asked for values.  Selecting the columns also makes
   DISTINCT, GROUP BY and aggregates the database's work rather than ours.
 
   Answers nil when the request is not one the store can project, and the
   caller falls back to reading the objects. */
-(CDSQLQuery *)_projectionQueryForRequest:(NSFetchRequest *)request
                                   entity:(NSEntityDescription *)entity
                                 whereSQL:(NSString *)whereSQL
                                 bindings:(NSArray *)bindings
                                    joins:(NSArray *)joins
                               orderBySQL:(NSString *)orderBySQL
                                    names:(NSMutableArray *)names
                              resultTypes:(NSMutableDictionary *)resultTypesByName {
   NSArray *fetchProperties=[request propertiesToFetch];

   if([fetchProperties count]==0)
    return nil;   /* "everything" still goes through the objects */

   CDSQLQuery          *query=[CDSQLQuery queryFromTable:quoted(tableNameForEntity(entity)) alias:CDSQLOuterAlias];
   NSMutableDictionary *expressionsByName=[NSMutableDictionary dictionary];

   /* Carried through the select list and the HAVING clause: the joins an
      aggregate over a relationship needs, and the rule that keeps them
      countable (see -_joinedAliasForSegments:...). */
   NSMutableDictionary *joinState=[NSMutableDictionary dictionaryWithObject:[NSMutableDictionary dictionary] forKey:@"aliases"];
   NSMutableArray      *plainNames=[NSMutableArray array];
   BOOL                 aggregated=NO;

   for(id fetchProperty in fetchProperties){
    NSString *name=nil;
    NSString *expression=nil;

    if([fetchProperty isKindOfClass:[NSExpressionDescription class]] && isDistanceExpression([(NSExpressionDescription *)fetchProperty expression])){
     /* A distance, one per row - which the request may sort by. */
     double point[2];

     name=[(NSExpressionDescription *)fetchProperty name];
     expression=[self _distanceSQLOf:[(NSExpressionDescription *)fetchProperty expression] entity:entity latitude:NULL longitude:NULL point:point];
     if(expression!=nil && name!=nil && resultTypesByName!=nil)
      [resultTypesByName setObject:[NSNumber numberWithUnsignedInteger:NSDoubleAttributeType] forKey:name];
     if(expression!=nil)
      [plainNames addObject:name];
    }
    else if([fetchProperty isKindOfClass:[NSExpressionDescription class]]){
     name=[(NSExpressionDescription *)fetchProperty name];
     expression=[self _aggregateSQLForExpressionDescription:fetchProperty entity:entity query:query joins:joinState];

     /* What the request says the aggregate answers with.  Without it a
        MAX over a text column would be read back as a number, which is
        how "Globex" became 0. */
     if(expression!=nil && name!=nil && resultTypesByName!=nil)
      [resultTypesByName setObject:[NSNumber numberWithUnsignedInteger:[(NSExpressionDescription *)fetchProperty expressionResultType]]
                            forKey:name];

     if(expression!=nil)
      aggregated=YES;
    }
    else {
     name=[fetchProperty isKindOfClass:[NSString class]]?fetchProperty:[(NSPropertyDescription *)fetchProperty name];

     NSPropertyDescription *property=[propertiesForEntityChain(entity) objectForKey:name];

     if(attributeHasColumn(property)){
      expression=[NSString stringWithFormat:@"%@.%@",CDSQLOuterAlias,quoted(columnOfProperty(property))];
      [plainNames addObject:name];
     }
    }

    if(name==nil || expression==nil)
     return nil;

    [query selectExpression:expression];
    [names addObject:name];
    [expressionsByName setObject:expression forKey:name];
   }

   for(NSString *join in joins)
    [query addJoin:join];

   [query addCondition:[NSString stringWithFormat:@"%@.\"Z_ENT\" IN (%@)",CDSQLOuterAlias,[self _entityIDListForEntity:entity includesSubentities:[request includesSubentities]]]];
   [query addCondition:(whereSQL!=nil)?[NSString stringWithFormat:@"(%@)",whereSQL]:nil];
   [[query parameters] addObjectsFromArray:bindings];

   BOOL grouped=([[request propertiesToGroupBy] count]>0);

   for(id groupedProperty in [request propertiesToGroupBy]){
    NSString              *name=[groupedProperty isKindOfClass:[NSString class]]?groupedProperty:[(NSPropertyDescription *)groupedProperty name];
    NSPropertyDescription *property=[propertiesForEntityChain(entity) objectForKey:name];

    if(!attributeHasColumn(property))
     return nil;

    NSString *expression=[NSString stringWithFormat:@"%@.%@",CDSQLOuterAlias,quoted(columnOfProperty(property))];

    /* A grouped column can be named in HAVING and in ORDER BY whether or
       not the request also selected it. */
    if([expressionsByName objectForKey:name]==nil)
     [expressionsByName setObject:expression forKey:name];

    [query addGroupBy:expression];
   }

   /* A column that is neither aggregated nor grouped has no single value
      per row, and every dialect says so.  Rather than build a statement the
      server will reject, decline and let the framework shape the rows. */
   if(aggregated){
    for(NSString *name in plainNames){
     BOOL isGrouped=NO;

     for(id groupedProperty in [request propertiesToGroupBy]){
      NSString *groupedName=[groupedProperty isKindOfClass:[NSString class]]?groupedProperty:[(NSPropertyDescription *)groupedProperty name];

      if([groupedName isEqualToString:name])
       isGrouped=YES;
     }

     if(!isGrouped)
      return nil;
    }
   }

   if([request havingPredicate]!=nil){
    NSString *having=[self _translateProjectedPredicate:[request havingPredicate] expressions:expressionsByName entity:entity query:query joins:joinState bindings:[query parameters]];

    if(having==nil)
     return nil;

    [query setHaving:having];
   }

   [query setDistinct:[request returnsDistinctResults]];

   if([[request sortDescriptors] count]>0){
    /* A grouped query can only sort by what it selects; an ungrouped one
       may sort by any column, which is what orderBySQL already holds. */
    NSString *projectedOrder=[self _translateProjectedSortDescriptors:[request sortDescriptors] expressions:expressionsByName];

    if(projectedOrder!=nil)
     [query addOrderBy:projectedOrder];
    else if(!grouped && [orderBySQL length]>0)
     [query addOrderBy:orderBySQL];
    else
     return nil;
   }

   [query setLimit:[request fetchLimit] offset:[request fetchOffset]];

   return query;
}

-(NSArray *)_projectedRowsForRequest:(NSFetchRequest *)request
                              entity:(NSEntityDescription *)entity
                            whereSQL:(NSString *)whereSQL
                            bindings:(NSArray *)bindings
                               joins:(NSArray *)joins
                          orderBySQL:(NSString *)orderBySQL
                               error:(NSError **)error {
   NSMutableArray      *names=[NSMutableArray array];
   NSMutableDictionary *resultTypesByName=[NSMutableDictionary dictionary];
   CDSQLQuery          *query=[self _projectionQueryForRequest:request entity:entity whereSQL:whereSQL bindings:bindings joins:joins orderBySQL:orderBySQL names:names resultTypes:resultTypesByName];

   if(query==nil)
    return nil;

   id<CDSQLResult> result=[self execute:[query SQL] parameters:[query parameters] error:error];

   if(result==nil)
    return nil;

   /* The values come back as the attributes they were selected from.  An
      aggregate has no attribute, so it is read as the type its expression
      description declared - MAX over a name is a name - and only when it
      declared none is the text read as a number. */
   NSMutableArray *rows=[NSMutableArray array];
   NSUInteger      i,rowCount=[result rowCount];

   for(i=0;i<rowCount;i++){
    NSMutableDictionary *row=[NSMutableDictionary dictionary];
    NSUInteger           column;

    for(column=0;column<[names count];column++){
     NSString              *name=[names objectAtIndex:column];
     NSPropertyDescription *property=[propertiesForEntityChain(entity) objectForKey:name];
     id                     value=nil;

     if([result isNullAtRow:i column:column])
      continue;

     NSNumber *declaredType=[resultTypesByName objectForKey:name];

     if([property isKindOfClass:[NSAttributeDescription class]]){
      value=attributeValueFromResult(result,(int)i,(int)column,(NSAttributeDescription *)property);
      if(value!=nil && attributeStoresExternally(property))
       value=[self _valueOfStoredExternalData:value];
     }
     else if(declaredType!=nil && [declaredType unsignedIntegerValue]!=NSUndefinedAttributeType){
      NSAttributeDescription *described=[[[NSAttributeDescription alloc] init] autorelease];

      [described setName:name];
      [described setAttributeType:[declaredType unsignedIntegerValue]];

      value=attributeValueFromResult(result,(int)i,(int)column,described);
     }
     else {
      NSString *text=[result stringAtRow:i column:column];

      value=([text rangeOfString:@"."].location!=NSNotFound)
          ?(id)[NSNumber numberWithDouble:[text doubleValue]]
          :(id)[NSNumber numberWithLongLong:[text longLongValue]];
     }

     if(value!=nil)
      [row setObject:value forKey:name];
    }

    [rows addObject:row];
   }

   return rows;
}

/* Whether the rows are one per object, or fewer.  Used to refuse a
   request the store said it would shape and then could not, rather than
   quietly answering ungrouped rows. */
static BOOL requestReshapesRows(NSFetchRequest *request){
   if([[request propertiesToGroupBy] count]>0 || [request havingPredicate]!=nil)
    return YES;

   /* An aggregate collapses the rows; a plain expression description does
      not, and the older object-built path still answers those. */
   for(id fetchProperty in [request propertiesToFetch])
    if([fetchProperty isKindOfClass:[NSExpressionDescription class]] &&
       [[(NSExpressionDescription *)fetchProperty expression] expressionType]==NSFunctionExpressionType &&
       !isDistanceExpression([(NSExpressionDescription *)fetchProperty expression]))
     return YES;

   return NO;
}

/* Answers whether this store can produce the dictionary rows itself.
 
   The framework asks this - by respondsToSelector:, so it is a courtesy,
   not a contract - before it decides to fetch every object and group them
   in memory.  A grouped request answered here is one statement; answered
   there it is the whole table.
 
   The answer is not a guess: it builds the very query the fetch would run
   and says yes if it came out.  What cannot be built - an aggregate over a
   relationship, a predicate that does not translate exactly, a sort on
   something the grouped query does not select - is left to the framework,
   which is still right, only slower. */
-(BOOL)_canShapeDictionaryRequest:(NSFetchRequest *)request {
   if([request resultType]!=NSDictionaryResultType)
    return NO;

   NSEntityDescription *entity=[self _entityForFetchRequest:request];

   if(entity==nil)
    return NO;

   NSMutableArray *bindings=[NSMutableArray array];
   NSString       *whereSQL=nil;
   NSPredicate    *residual=nil;

   if([request predicate]!=nil){
    whereSQL=[self _translatePredicate:[request predicate] entity:entity bindings:bindings residual:&residual];

    if(residual!=nil)
     return NO;   /* rows would be filtered after grouping, which is not the same result */
   }

   NSMutableArray      *sortJoins=[NSMutableArray array];
   NSMutableDictionary *sortAliases=[NSMutableDictionary dictionary];
   NSString            *orderBySQL=nil;

   if([[request sortDescriptors] count]>0){
    orderBySQL=[self _translateSortDescriptors:[request sortDescriptors] entity:entity joins:sortJoins joinedBy:sortAliases];

    if(orderBySQL==nil)
     [sortJoins removeAllObjects];
   }

   return [self _projectionQueryForRequest:request entity:entity whereSQL:whereSQL bindings:bindings joins:sortJoins orderBySQL:orderBySQL names:[NSMutableArray array] resultTypes:nil]!=nil;
}

/* Answers whether a fetch of this request would be answered by the
   database whole: its predicate translated with nothing left over to
   evaluate in memory, and its sort descriptors with nothing left to sort
   there.  A caller with a bound of its own - so many rows read and no
   more - asks this, by respondsToSelector:, before it fetches, since the
   fetch itself answers rightly either way and only how much it reads
   differs.  As with -_canShapeDictionaryRequest:, the answer is the
   translation the fetch would make, not a guess. */
-(BOOL)_answersFetchRequestInDatabase:(NSFetchRequest *)request {
   NSEntityDescription *entity=[self _entityForFetchRequest:request];

   if(entity==nil)
    return NO;

   if([request predicate]!=nil){
    NSPredicate *residual=nil;

    [self _translatePredicate:[request predicate] entity:entity bindings:[NSMutableArray array] residual:&residual];
    if(residual!=nil)
     return NO;
   }

   /* A dictionary request may sort by what it selects - the nearest
      first, by a distance it fetches - which is its own query's to say. */
   if([request resultType]==NSDictionaryResultType && [[request propertiesToFetch] count]>0 &&
      [self _canShapeDictionaryRequest:request])
    return YES;

   if([request resultType]!=NSCountResultType && [[request sortDescriptors] count]>0 &&
      [self _translateSortDescriptors:[request sortDescriptors] entity:entity joins:[NSMutableArray array] joinedBy:[NSMutableDictionary dictionary]]==nil)
    return NO;

   return YES;
}

/* ------------------------------------------------------------------ */
#pragma mark - Fetching
/* ------------------------------------------------------------------ */

/* The Z_ENT list of an entity and its subentities, as SQL literals. */
-(NSString *)_entityIDListForEntity:(NSEntityDescription *)entity includesSubentities:(BOOL)includesSubentities {
   NSMutableArray *entityIDs=[NSMutableArray array];

   if(includesSubentities)
    [self _collectEntityIDsOfEntity:entity into:entityIDs];
   else
    [entityIDs addObject:[NSNumber numberWithLongLong:[self _entityIDForEntity:entity]]];

   return [entityIDs componentsJoinedByString:@", "];
}

/* -1 on failure, so that a count of zero is not mistaken for one. */
-(long long)_countForEntity:(NSEntityDescription *)entity includesSubentities:(BOOL)includesSubentities whereSQL:(NSString *)whereSQL bindings:(NSArray *)bindings error:(NSError **)error {
   if([_entityIDs objectForKey:[entity name]]==nil)
    return 0;

   CDSQLQuery *query=[CDSQLQuery queryFromTable:quoted(tableNameForEntity(entity)) alias:CDSQLOuterAlias];

   [query selectExpression:@"COUNT(*)"];
   [query addCondition:[NSString stringWithFormat:@"%@.\"Z_ENT\" IN (%@)",CDSQLOuterAlias,[self _entityIDListForEntity:entity includesSubentities:includesSubentities]]];
   [query addCondition:(whereSQL!=nil)?[NSString stringWithFormat:@"(%@)",whereSQL]:nil];
   [[query parameters] addObjectsFromArray:bindings];

   id<CDSQLResult> result=[self execute:[query SQL] parameters:[query parameters] error:error];

   if(result==nil)
    return -1;

   return ([result rowCount]>0)?[result longLongAtRow:0 column:0]:0;
}

-(NSArray *)_fetchObjectIDsForEntity:(NSEntityDescription *)entity includesSubentities:(BOOL)includesSubentities whereSQL:(NSString *)whereSQL bindings:(NSArray *)bindings orderBySQL:(NSString *)orderBySQL joins:(NSArray *)joins fetchLimit:(NSUInteger)fetchLimit fetchOffset:(NSUInteger)fetchOffset error:(NSError **)error {
   if([_entityIDs objectForKey:[entity name]]==nil)
    return [NSArray array];

   CDSQLQuery *query=[CDSQLQuery queryFromTable:quoted(tableNameForEntity(entity)) alias:CDSQLOuterAlias];

   [query selectExpression:[NSString stringWithFormat:@"%@.\"Z_PK\"",CDSQLOuterAlias]];
   [query selectExpression:[NSString stringWithFormat:@"%@.\"Z_ENT\"",CDSQLOuterAlias]];

   for(NSString *join in joins)
    [query addJoin:join];

   /* The Z_ENT list holds one trusted integer literal per entity in the
      model subtree, so it is bounded by the model size. */
   [query addCondition:[NSString stringWithFormat:@"%@.\"Z_ENT\" IN (%@)",CDSQLOuterAlias,[self _entityIDListForEntity:entity includesSubentities:includesSubentities]]];
   [query addCondition:(whereSQL!=nil)?[NSString stringWithFormat:@"(%@)",whereSQL]:nil];
   [[query parameters] addObjectsFromArray:bindings];

   if([orderBySQL length]>0)
    [query addOrderBy:orderBySQL];
   [query addOrderBy:[NSString stringWithFormat:@"%@.\"Z_PK\"",CDSQLOuterAlias]];

   [query setLimit:fetchLimit offset:fetchOffset];

   NSString *sql=[query SQL];

   bindings=[query parameters];

   id<CDSQLResult> result=[self execute:sql parameters:bindings error:error];

   if(result==nil)
    return nil;

   NSMutableArray *objectIDs=[NSMutableArray array];
   int             i,count=(int)[result rowCount];

   for(i=0;i<count;i++){
    long long            primaryKey=[result longLongAtRow:i column:0];
    NSEntityDescription *rowEntity=[self _entityForEntityID:[result longLongAtRow:i column:1]];

    if(rowEntity==nil)
     rowEntity=entity;

    [objectIDs addObject:[[self newObjectIDForEntity:rowEntity referenceObject:referenceObjectForPrimaryKey(primaryKey)] autorelease]];
   }

   
   return objectIDs;
}

/* [request entity] is nil for a request built from an entity name alone. */
-(NSEntityDescription *)_entityForFetchRequest:(NSFetchRequest *)request {
   NSString *name=[request entityName];

   /* A request made with an entity's name has no entity until a context
      has run it - asking it for one then raises, on both frameworks - and
      a caller may ask -_answersFetchRequestInDatabase: before it does. */
   if(name!=nil){
    NSEntityDescription *named=[[[[self persistentStoreCoordinator] managedObjectModel] entitiesByName] objectForKey:name];

    if(named!=nil)
     return named;
   }

   NSEntityDescription *entity=[request entity];

   if(entity!=nil)
    return entity;

   if(name==nil)
    return nil;

   return [[[[self persistentStoreCoordinator] managedObjectModel] entitiesByName] objectForKey:name];
}

-(id)_executeFetchRequest:(NSFetchRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   NSEntityDescription *entity=[self _entityForFetchRequest:request];

   if(entity==nil){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:@"fetch request without a resolvable entity" forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   /* Predicates and sort descriptors are translated to SQL when possible;
      anything that would not translate exactly is evaluated in memory, and
      the limit/offset can only be pushed down when nothing is. */
   NSMutableArray *bindings=[NSMutableArray array];
   NSString       *whereSQL=nil;
   NSPredicate    *residualPredicate=nil;

   if([request predicate]!=nil)
    whereSQL=[self _translatePredicate:[request predicate] entity:entity bindings:bindings residual:&residualPredicate];

   /* A point's spatial index finds the rows that may match first. */
   NSString *spatial=[self _spatialConditionForPredicate:[request predicate] entity:entity];

   if(spatial!=nil)
    whereSQL=(whereSQL!=nil)?[NSString stringWithFormat:@"%@ AND (%@)",spatial,whereSQL]:spatial;

   BOOL predicateInSQL=(residualPredicate==nil);

   BOOL countOnly=([request resultType]==NSCountResultType);

   NSString            *orderBySQL=nil;
   NSMutableArray      *sortJoins=[NSMutableArray array];
   NSMutableDictionary *sortAliases=[NSMutableDictionary dictionary];
   BOOL                 sortsInSQL=YES;

   if(!countOnly && [[request sortDescriptors] count]>0){
    orderBySQL=[self _translateSortDescriptors:[request sortDescriptors] entity:entity joins:sortJoins joinedBy:sortAliases];
    sortsInSQL=(orderBySQL!=nil);

    if(!sortsInSQL)
     [sortJoins removeAllObjects];
   }

   BOOL       filtersInMemory=(!predicateInSQL || !sortsInSQL);
   NSUInteger sqlLimit=filtersInMemory?0:[request fetchLimit];
   NSUInteger sqlOffset=filtersInMemory?0:[request fetchOffset];

   /* A count the database can answer is asked of it as a count: fetching
      every matching key only to take the length of the array reads the
      whole result set for a single number. */
   if(countOnly && predicateInSQL && [request fetchLimit]==0 && [request fetchOffset]==0){
    long long count=[self _countForEntity:entity includesSubentities:[request includesSubentities] whereSQL:whereSQL bindings:bindings error:error];

    if(count<0)
     return nil;

    return [NSArray arrayWithObject:[NSNumber numberWithUnsignedInteger:(NSUInteger)count]];
   }

   /* Values, not objects: read the columns and be done, when everything
      the request asks for can be expressed in the query. */
   if([request resultType]==NSDictionaryResultType && predicateInSQL){
    NSError *projectionError=nil;
    NSArray *rows=[self _projectedRowsForRequest:request entity:entity whereSQL:whereSQL bindings:bindings joins:sortJoins orderBySQL:orderBySQL error:&projectionError];

    if(rows!=nil)
     return rows;
    if(projectionError!=nil && error!=NULL)
     *error=projectionError;
    if(projectionError!=nil)
     return nil;
   }

   /* Below here rows are built from objects, one row each.  That is not an
      answer to a grouped or aggregated request, so say so instead of
      returning rows of the wrong shape. */
   if([request resultType]==NSDictionaryResultType && requestReshapesRows(request)){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:@"the store cannot express this grouped or aggregated fetch request" forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   NSArray *objectIDs=[self _fetchObjectIDsForEntity:entity includesSubentities:[request includesSubentities] whereSQL:whereSQL bindings:bindings orderBySQL:orderBySQL joins:sortJoins fetchLimit:sqlLimit fetchOffset:sqlOffset error:error];

   if(objectIDs==nil)
    return nil;

   if(countOnly && predicateInSQL)
    return [NSArray arrayWithObject:[NSNumber numberWithUnsignedInteger:[objectIDs count]]];

   /* IDs the query answered alone are the answer: no object is
      registered for them. */
   if([request resultType]==NSManagedObjectIDResultType && !filtersInMemory)
    return objectIDs;

   NSMutableArray *objects=[NSMutableArray array];

   for(NSManagedObjectID *objectID in objectIDs)
    [objects addObject:[context objectWithID:objectID]];

   /* Only what SQL could not answer, over the rows it did. */
   if(residualPredicate!=nil)
    [objects filterUsingPredicate:residualPredicate];

   if([[request sortDescriptors] count]>0 && !sortsInSQL)
    [objects sortUsingDescriptors:[request sortDescriptors]];

   if(filtersInMemory){
    NSUInteger offset=[request fetchOffset];
    NSUInteger limit=[request fetchLimit];

    if(offset>0){
     if(offset>=[objects count])
      [objects removeAllObjects];
     else
      [objects removeObjectsInRange:NSMakeRange(0,offset)];
    }

    if(limit>0 && [objects count]>limit)
     [objects removeObjectsInRange:NSMakeRange(limit,[objects count]-limit)];
   }

   if(countOnly)
    return [NSArray arrayWithObject:[NSNumber numberWithUnsignedInteger:[objects count]]];

   if([request resultType]==NSDictionaryResultType){
    NSMutableArray *names=[NSMutableArray array];
    NSArray        *fetchProperties=[request propertiesToFetch];

    if([fetchProperties count]>0){
     for(id fetchProperty in fetchProperties)
      [names addObject:[fetchProperty isKindOfClass:[NSString class]]?fetchProperty:[(NSPropertyDescription *)fetchProperty name]];
    }
    else
     [names addObjectsFromArray:[[[entity attributesByName] allKeys] sortedArrayUsingSelector:@selector(compare:)]];

    NSMutableArray *rows=[NSMutableArray array];

    /* Rows of the attributes only, asked for by name: relationships are
       no part of a row, and asked for they would be read as objects. */
    NSDictionary   *propertiesByName=[entity propertiesByName];
    NSMutableArray *attributeNames=[NSMutableArray array];

    for(NSString *name in names)
     if([[propertiesByName objectForKey:name] isKindOfClass:[NSAttributeDescription class]])
      [attributeNames addObject:name];

    for(NSManagedObject *object in objects){
     NSDictionary        *snapshot=[object committedValuesForKeys:attributeNames];
     NSMutableDictionary *row=[NSMutableDictionary dictionary];

     for(NSString *name in attributeNames){
      id value=[snapshot objectForKey:name];

      if(value==nil || value==[NSNull null])
       continue;
      [row setObject:value forKey:name];
     }

     if([request returnsDistinctResults] && [rows containsObject:row])
      continue;
     [rows addObject:row];
    }

    return rows;
   }

   if([request resultType]==NSManagedObjectIDResultType){
    NSMutableArray *result=[NSMutableArray array];

    for(NSManagedObject *object in objects)
     [result addObject:[object objectID]];

    return result;
   }

   return objects;
}

/* ------------------------------------------------------------------ */
#pragma mark - Saving
/* ------------------------------------------------------------------ */

-(BOOL)_writeToManyRelationshipsForObject:(NSManagedObject *)object error:(NSError **)error {
   NSEntityDescription *entity=[object entity];
   NSDictionary        *properties=propertiesForEntityChain(entity);
   long long            primaryKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:[object objectID]]);

   for(NSString *name in properties){
    NSPropertyDescription *property=[properties objectForKey:name];

    if(![property isKindOfClass:[NSRelationshipDescription class]])
     continue;

    NSRelationshipDescription *relationship=(NSRelationshipDescription *)property;

    if(![relationship isToMany])
     continue;

    id members=[object valueForKey:name];

    if(relationshipUsesJoinTable(relationship)){
     NSDictionary *join=[self _joinSpecForRelationship:relationship];
     NSString     *deleteSQL=[NSString stringWithFormat:@"DELETE FROM %@ WHERE %@ = %lld",
                                                        quoted([join objectForKey:@"table"]),
                                                        quoted([join objectForKey:@"ownerColumn"]),
                                                        primaryKey];

     if(![self command:deleteSQL parameters:nil error:error])
      return NO;

     /* Both sides of a many-to-many rewrite the same join rows, so every
        insert carries BOTH order columns - otherwise whichever side saves
        last would wipe the other side's order. */
     NSRelationshipDescription *inverse=[relationship inverseRelationship];
     long long                  position=0;

     for(NSManagedObject *member in members){
      long long        memberKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:[member objectID]]);
      NSMutableString *columns=[NSMutableString stringWithFormat:@"%@, %@",
                                                                 quoted([join objectForKey:@"ownerColumn"]),
                                                                 quoted([join objectForKey:@"destinationColumn"])];
      NSMutableString *values=[NSMutableString stringWithFormat:@"%lld, %lld",primaryKey,memberKey];
      NSMutableArray  *updated=[NSMutableArray array];

      if([relationship isOrdered]){
       NSString *column=quoted(orderColumnForRelationship(relationship));

       [columns appendFormat:@", %@",column];
       [values appendFormat:@", %lld",position];
       [updated addObject:column];
      }

      if([inverse isOrdered]){
       NSString  *column=quoted(memberOrderColumnForRelationship(relationship));
       id         memberSide=[member valueForKey:[inverse name]];
       NSUInteger inversePosition=(memberSide!=nil)?[memberSide indexOfObject:object]:NSNotFound;

       [columns appendFormat:@", %@",column];
       if(inversePosition!=NSNotFound)
        [values appendFormat:@", %llu",(unsigned long long)inversePosition];
       else
        [values appendString:@", NULL"];
       [updated addObject:column];
      }

      /* SQLite's INSERT OR REPLACE, as this database spells it. */
      NSString *insertSQL=[NSString stringWithFormat:@"INSERT INTO %@ (%@) VALUES (%@)%@",
                                                     quoted([join objectForKey:@"table"]),columns,values,
                                                     [self upsertClauseForColumns:updated
                                                                       keyColumns:[NSArray arrayWithObjects:
                                                                                      quoted([join objectForKey:@"ownerColumn"]),
                                                                                      quoted([join objectForKey:@"destinationColumn"]),
                                                                                      nil]]];

      if(![self command:insertSQL parameters:nil error:error])
       return NO;
      position++;
     }
    }
    else {
     /* Foreign key on the destination table (the inverse is to-one). */
     NSRelationshipDescription *inverse=[relationship inverseRelationship];
     NSString                  *destinationTable=quoted(tableNameForEntity([relationship destinationEntity]));
     NSString                  *foreignKeyColumn=quoted(columnOfProperty(inverse));
     /* A member that left an ordered to-many keeps no place in it. */
     NSString                  *clearOrder=[relationship isOrdered]?[NSString stringWithFormat:@", %@ = NULL",quoted(foreignKeyOrderColumn(relationship))]:@"";
     NSString                  *clearSQL=[NSString stringWithFormat:@"UPDATE %@ SET %@ = NULL%@ WHERE %@ = %lld%@",destinationTable,foreignKeyColumn,clearOrder,foreignKeyColumn,primaryKey,
                                                                    [self _andOnlyRowsOfEntity:[relationship destinationEntity] column:@"\"Z_ENT\""]];

     if(![self command:clearSQL parameters:nil error:error])
      return NO;

     long long position=0;

     for(NSManagedObject *member in members){
      long long memberKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:[member objectID]]);
      NSString *setSQL;

      if([relationship isOrdered])
       setSQL=[NSString stringWithFormat:@"UPDATE %@ SET %@ = %lld, %@ = %lld WHERE \"Z_PK\" = %lld",
                                         destinationTable,foreignKeyColumn,primaryKey,
                                         quoted(foreignKeyOrderColumn(relationship)),position,memberKey];
      else
       setSQL=[NSString stringWithFormat:@"UPDATE %@ SET %@ = %lld WHERE \"Z_PK\" = %lld",destinationTable,foreignKeyColumn,primaryKey,memberKey];

      if(![self command:setSQL parameters:nil error:error])
       return NO;
      position++;
     }
    }
   }

   return YES;
}

/* The row as it now stands in the database, for the persistedSnapshot of a
   merge conflict. */
-(NSDictionary *)_persistedSnapshotForObjectID:(NSManagedObjectID *)objectID {
   NSIncrementalStoreNode *node=[self _newNodeForObjectID:objectID error:NULL];

   if(node==nil)
    return nil;

   NSMutableDictionary *snapshot=[NSMutableDictionary dictionary];
   NSDictionary        *attributes=[[objectID entity] attributesByName];

   for(NSString *name in attributes){
    id value=[node valueForPropertyDescription:[attributes objectForKey:name]];

    if(value!=nil && value!=[NSNull null])
     [snapshot setObject:value forKey:name];
   }
   [node release];

   return snapshot;
}

/* Builds the conflict reported when an update found its row already
   changed.  cachedSnapshot is left nil: this store remembers the version of
   each row it has read but not the values, which the framework is holding
   anyway. */
-(NSMergeConflict *)_conflictForObject:(NSManagedObject *)object expectedVersion:(unsigned long long)expectedVersion {
   NSManagedObjectID *objectID=[object objectID];
   long long          primaryKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID]);
   NSString          *sql=[NSString stringWithFormat:@"SELECT \"Z_OPT\" FROM %@ WHERE \"Z_PK\" = %lld",quoted(tableNameForEntity([objectID entity])),primaryKey];
   id<CDSQLResult>    result=[self execute:sql parameters:nil error:NULL];
   unsigned long long currentVersion=0;

   if(result!=nil){
    if((int)[result rowCount]>0 && ![result isNullAtRow:0 column:0])
     currentVersion=(unsigned long long)[result longLongAtRow:0 column:0];
       }

   return [[[NSMergeConflict alloc] initWithSource:object
                                        newVersion:(NSUInteger)currentVersion
                                        oldVersion:(NSUInteger)expectedVersion
                                    cachedSnapshot:nil
                                 persistedSnapshot:(currentVersion!=0)?[self _persistedSnapshotForObjectID:objectID]:nil] autorelease];
}

/* The columns a row of object's entity is written to - attributes but
   generated ones, and to-ones - and object's values for them, as
   parameters; storedExternal is what an updated row holds for its
   external values now (empty for a new row). */
-(BOOL)_columns:(NSMutableArray *)names parameters:(NSMutableArray *)parameters ofObject:(NSManagedObject *)object storedExternal:(NSDictionary *)storedExternal error:(NSError **)error {
   NSEntityDescription *entity=[object entity];
   NSDictionary        *properties=columnPropertiesForEntityChain(entity);

   for(NSString *name in [[properties allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    NSPropertyDescription *property=[properties objectForKey:name];
    id                     text=nil;

    if(isCompositeLeafKey(name))
     /* A composite's element, by its path through the dictionary, kept in
        its column. */
     text=textParameterForAttribute((NSAttributeDescription *)property,[object valueForKeyPath:name]);
    else if(attributeStoresExternally(property)){
     NSData   *stored=[storedExternal objectForKey:name];
     NSString *storedName=externalReferenceName(stored);
     id        current=[object valueForKey:name];

     if(storedName!=nil && [[object changedValues] objectForKey:name]==nil &&
        (![current respondsToSelector:@selector(externalDataName)] || [[current externalDataName] isEqualToString:storedName]))
      text=parameterFromData(stored);
     else {
      if(storedName!=nil)
       [_externalDataReleased addObject:storedName];
      if(current!=nil){
       NSData *encoded=[self _storedExternalValue:current error:error];

       if(encoded==nil)
        return NO;
       text=parameterFromData(encoded);
      }
     }
    }
    else if([property isKindOfClass:[NSAttributeDescription class]]){
     NSAttributeDescription *attribute=(NSAttributeDescription *)property;

     /* A generated column is computed by PostgreSQL and cannot be
        assigned. */
     if(generatedColumnSourceName(attribute,entity)!=nil)
      continue;

     text=textParameterForAttribute(attribute,[object valueForKey:name]);
    }
    else if([property isKindOfClass:[NSRelationshipDescription class]] && ![(NSRelationshipDescription *)property isToMany]){
     NSManagedObject *destination=[object valueForKey:name];

     if(destination!=nil)
      text=[NSString stringWithFormat:@"%lld",primaryKeyFromReferenceObject([self referenceObjectForObjectID:[destination objectID]])];
    }
    else
     continue;

    [names addObject:columnOf(entity,name)];
    [parameters addObject:(text!=nil)?(id)text:(id)[NSNull null]];
   }

   return YES;
}

/* New rows, as many to a statement as fit - INSERT ... VALUES (...), (...)
   - rather than a round trip to the server for each: each entity's in
   chunks of up to 100 rows, fewer for an entity of many columns, so that
   a statement stays well inside both servers' limit on parameters.  A
   full chunk's statement is the same each time and is prepared; the last,
   shorter one is run as it is. */
-(BOOL)_insertRowsForObjects:(NSArray *)objects error:(NSError **)error {
   NSMutableDictionary *byEntity=[NSMutableDictionary dictionary];
   NSMutableArray      *entityNames=[NSMutableArray array];

   for(NSManagedObject *object in objects){
    NSString       *name=[[object entity] name];
    NSMutableArray *group=[byEntity objectForKey:name];

    if(group==nil){
     group=[NSMutableArray array];
     [byEntity setObject:group forKey:name];
     [entityNames addObject:name];
    }
    [group addObject:object];
   }

   for(NSString *entityName in entityNames){
    NSArray             *group=[byEntity objectForKey:entityName];
    NSEntityDescription *entity=[[group objectAtIndex:0] entity];
    NSMutableArray      *names=nil;
    NSMutableArray      *rows=[NSMutableArray arrayWithCapacity:[group count]];

    for(NSManagedObject *object in group){
     NSMutableArray *rowNames=[NSMutableArray array];
     NSMutableArray *parameters=[NSMutableArray array];

     if(![self _columns:rowNames parameters:parameters ofObject:object storedExternal:[NSDictionary dictionary] error:error])
      return NO;
     if(names==nil)
      names=rowNames;
     [parameters addObject:[NSString stringWithFormat:@"%lld",primaryKeyFromReferenceObject([self referenceObjectForObjectID:[object objectID]])]];
     [parameters addObject:[NSString stringWithFormat:@"%lld",[self _entityIDForEntity:entity]]];
     [parameters addObject:@"1"];
     [rows addObject:parameters];
    }

    NSUInteger      width=[names count]+3;
    NSUInteger      perStatement=MAX((NSUInteger)1,MIN((NSUInteger)100,(NSUInteger)30000/width));
    NSMutableArray *columns=[NSMutableArray arrayWithCapacity:width];
    NSUInteger      start;

    for(NSString *name in names)
     [columns addObject:quoted(name)];
    [columns addObjectsFromArray:[NSArray arrayWithObjects:@"\"Z_PK\"",@"\"Z_ENT\"",@"\"Z_OPT\"",nil]];

    for(start=0;start<[rows count];start+=perStatement){
     NSUInteger      count=MIN(perStatement,[rows count]-start);
     NSString       *sqlKey=[NSString stringWithFormat:@"insert %lu %@",(unsigned long)count,entityName];
     NSString       *sql=[_rowSQL objectForKey:sqlKey];
     NSMutableArray *parameters=[NSMutableArray arrayWithCapacity:count*width];
     NSUInteger      row,column;

     if(sql==nil){
      NSMutableArray *tuples=[NSMutableArray arrayWithCapacity:count];

      for(row=0;row<count;row++){
       NSMutableArray *placeholders=[NSMutableArray arrayWithCapacity:width];

       for(column=0;column<width;column++)
        [placeholders addObject:[NSString stringWithFormat:@"$%lu",(unsigned long)(row*width+column+1)]];
       [tuples addObject:[NSString stringWithFormat:@"(%@)",[placeholders componentsJoinedByString:@", "]]];
      }
      sql=[NSString stringWithFormat:@"INSERT INTO %@ (%@) VALUES %@",quoted(tableNameForEntity(entity)),[columns componentsJoinedByString:@", "],[tuples componentsJoinedByString:@", "]];
      if(count==perStatement){
       if(_rowSQL==nil)
        _rowSQL=[[NSMutableDictionary alloc] init];
       [_rowSQL setObject:sql forKey:sqlKey];
      }
     }

     for(row=start;row<start+count;row++)
      [parameters addObjectsFromArray:[rows objectAtIndex:row]];

     BOOL ran=(count==perStatement)?[self preparedCommand:sql parameters:parameters affected:NULL error:error]
                                   :[self command:sql parameters:parameters affected:NULL error:error];

     if(!ran)
      return NO;
    }

    /* The rows carry their first version. */
    for(NSManagedObject *object in group)
     [_rowVersions setObject:[NSNumber numberWithUnsignedLongLong:1] forKey:[self _versionKeyForObjectID:[object objectID]]];
   }
   return YES;
}

/* The SQL type of each column a row of entity is written to, by column
   name, as the schema made them. */
-(NSDictionary *)_columnTypesOfEntity:(NSEntityDescription *)entity {
   NSMutableDictionary *types=[NSMutableDictionary dictionary];
   NSDictionary        *properties=columnPropertiesForEntityChain(entity);

   for(NSString *name in properties){
    NSPropertyDescription *property=[properties objectForKey:name];

    if([property isKindOfClass:[NSAttributeDescription class]])
     [types setObject:[self _columnTypeForAttribute:(NSAttributeDescription *)property] forKey:columnOf(entity,name)];
    else if([property isKindOfClass:[NSRelationshipDescription class]] && ![(NSRelationshipDescription *)property isToMany])
     [types setObject:[self _bigIntegerType] forKey:columnOf(entity,name)];
   }
   return types;
}

/* Changed rows, as many to a statement as fit, each written only while it
   is still the version this store read: when a statement changes fewer
   rows than it was given, a row was changed meanwhile, and its rows are
   put back (to a savepoint) and left in oneByOne, to be written one at a
   time - which says which ones conflict.  So are rows never read by this
   store (no version to expect), and those of a dialect that cannot.  What
   a chunk's rows keep their external values under is read for all of them
   at once, locking them, as one row's is. */
-(BOOL)_updateRowsForObjects:(NSArray *)objects leaving:(NSMutableArray *)oneByOne error:(NSError **)error {
   NSMutableDictionary *byEntity=[NSMutableDictionary dictionary];
   NSMutableArray      *entityNames=[NSMutableArray array];

   for(NSManagedObject *object in objects){
    NSEntityDescription *entity=[object entity];

    if([_rowVersions objectForKey:[self _versionKeyForObjectID:[object objectID]]]==nil){
     [oneByOne addObject:object];
     continue;
    }

    NSMutableArray *group=[byEntity objectForKey:[entity name]];

    if(group==nil){
     group=[NSMutableArray array];
     [byEntity setObject:group forKey:[entity name]];
     [entityNames addObject:[entity name]];
    }
    [group addObject:object];
   }

   for(NSString *entityName in entityNames){
    NSArray             *group=[byEntity objectForKey:entityName];
    NSEntityDescription *entity=[[group objectAtIndex:0] entity];
    NSArray             *externalAttributes=[self _externalAttributesOfEntity:entity];
    NSDictionary        *typesByColumn=[self _columnTypesOfEntity:entity];
    NSUInteger           perStatement=0;
    NSUInteger           start;

    for(start=0;start<[group count];start+=perStatement){
     NSUInteger      remaining=[group count]-start;
     NSArray        *chunk;
     NSMutableArray *names=nil;
     NSMutableArray *parameters=[NSMutableArray array];
     NSUInteger      writtenBefore=[_externalDataWritten count],releasedBefore=[_externalDataReleased count];

     /* The chunk's size follows from the entity's width, known from its
        first row. */
     if(perStatement==0){
      NSMutableArray *probeNames=[NSMutableArray array];

      for(NSPropertyDescription *property in [propertiesForEntityChain(entity) allValues])
       if(([property isKindOfClass:[NSAttributeDescription class]] && generatedColumnSourceName((NSAttributeDescription *)property,entity)==nil) ||
          ([property isKindOfClass:[NSRelationshipDescription class]] && ![(NSRelationshipDescription *)property isToMany]))
        [probeNames addObject:property];
      perStatement=MAX((NSUInteger)1,MIN((NSUInteger)100,(NSUInteger)30000/([probeNames count]+2)));
     }
     chunk=[group subarrayWithRange:NSMakeRange(start,MIN(perStatement,remaining))];

     NSMutableDictionary *storedByKey=[NSMutableDictionary dictionary];
     NSMutableArray      *keys=[NSMutableArray arrayWithCapacity:[chunk count]];

     for(NSManagedObject *object in chunk)
      [keys addObject:[NSNumber numberWithLongLong:primaryKeyFromReferenceObject([self referenceObjectForObjectID:[object objectID]])]];

     if([externalAttributes count]>0){
      NSMutableArray *columns=[NSMutableArray arrayWithObject:@"\"Z_PK\""];

      for(NSAttributeDescription *attribute in externalAttributes)
       [columns addObject:quoted(columnOfProperty(attribute))];

      id<CDSQLResult> stored=[self execute:[NSString stringWithFormat:@"SELECT %@ FROM %@ WHERE \"Z_PK\" IN (%@) FOR UPDATE",[columns componentsJoinedByString:@", "],quoted(tableNameForEntity(entity)),[keys componentsJoinedByString:@", "]] parameters:nil error:error];
      int             row;

      if(stored==nil)
       return NO;
      for(row=0;row<(int)[stored rowCount];row++){
       NSMutableDictionary *values=[NSMutableDictionary dictionary];
       NSUInteger           i;

       for(i=0;i<[externalAttributes count];i++)
        if(![stored isNullAtRow:row column:i+1])
         [values setObject:[stored dataAtRow:row column:i+1] forKey:[[externalAttributes objectAtIndex:i] name]];
       [storedByKey setObject:values forKey:[NSNumber numberWithLongLong:[stored longLongAtRow:row column:0]]];
      }
     }

     NSUInteger i;

     for(i=0;i<[chunk count];i++){
      NSManagedObject *object=[chunk objectAtIndex:i];
      NSMutableArray  *rowNames=[NSMutableArray array];
      NSMutableArray  *values=[NSMutableArray array];
      NSDictionary    *stored=[storedByKey objectForKey:[keys objectAtIndex:i]];

      if(![self _columns:rowNames parameters:values ofObject:object storedExternal:(stored!=nil)?stored:[NSDictionary dictionary] error:error])
       return NO;
      if(names==nil)
       names=rowNames;
      [parameters addObject:[NSString stringWithFormat:@"%@",[keys objectAtIndex:i]]];
      [parameters addObject:[NSString stringWithFormat:@"%llu",[[_rowVersions objectForKey:[self _versionKeyForObjectID:[object objectID]]] unsignedLongLongValue]]];
      [parameters addObjectsFromArray:values];
     }

     NSString *sqlKey=[NSString stringWithFormat:@"update %lu %@",(unsigned long)[chunk count],entityName];
     NSString *sql=[_rowSQL objectForKey:sqlKey];

     if(sql==nil){
      NSMutableArray *types=[NSMutableArray arrayWithCapacity:[names count]];

      for(NSString *name in names)
       [types addObject:[typesByColumn objectForKey:name]];
      sql=[self batchUpdateSQLForTable:tableNameForEntity(entity) columns:names columnTypes:types rows:[chunk count]];
      if(sql!=nil && [chunk count]==perStatement){
       if(_rowSQL==nil)
        _rowSQL=[[NSMutableDictionary alloc] init];
       [_rowSQL setObject:sql forKey:sqlKey];
      }
     }

     long long affected=-1;

     if(sql!=nil){
      if(![self command:@"SAVEPOINT cd_rows" parameters:nil error:error])
       return NO;

      BOOL ran=([chunk count]==perStatement)?[self preparedCommand:sql parameters:parameters affected:&affected error:error]
                                            :[self command:sql parameters:parameters affected:&affected error:error];

      if(!ran)
       return NO;
     }

     if(affected!=(long long)[chunk count]){
      /* One of them was changed meanwhile (or the dialect cannot): none
         of these, then, and each on its own, to find which - which
         writes their external values, and lets go of the old, itself. */
      if(sql!=nil && (![self command:@"ROLLBACK TO SAVEPOINT cd_rows" parameters:nil error:error] ||
                      ![self command:@"RELEASE SAVEPOINT cd_rows" parameters:nil error:error]))
       return NO;
      while([_externalDataWritten count]>writtenBefore){
       [[self _externalDataStore] removeDataNamed:[_externalDataWritten lastObject] error:NULL];
       [_externalDataWritten removeLastObject];
      }
      while([_externalDataReleased count]>releasedBefore)
       [_externalDataReleased removeLastObject];
      [oneByOne addObjectsFromArray:chunk];
      continue;
     }
     if(![self command:@"RELEASE SAVEPOINT cd_rows" parameters:nil error:error])
      return NO;

     /* The rows now carry the next version. */
     for(NSManagedObject *object in chunk){
      NSString *key=[self _versionKeyForObjectID:[object objectID]];

      [_rowVersions setObject:[NSNumber numberWithUnsignedLongLong:[[_rowVersions objectForKey:key] unsignedLongLongValue]+1] forKey:key];
     }
    }
   }
   return YES;
}

-(BOOL)_writeRowForObject:(NSManagedObject *)object isInsert:(BOOL)isInsert conflict:(NSMergeConflict **)conflict error:(NSError **)error {
   NSEntityDescription *entity=[object entity];
   long long            primaryKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:[object objectID]]);
   NSMutableArray      *names=[NSMutableArray array];
   NSMutableArray      *parameters=[NSMutableArray array];
   NSNumber            *expectedVersion=nil;
   NSArray             *externalAttributes=[self _externalAttributesOfEntity:entity];
   NSMutableDictionary *storedExternal=[NSMutableDictionary dictionary];

   /* What an updated row holds for its external values now: a value the
      object has not changed keeps what it is kept under, unless the
      object's value says it is kept under another name.  Read locking
      the row (FOR UPDATE): no one changes what it names before this
      request writes it, and the read takes no snapshot - MariaDB 11.6 on
      (innodb_snapshot_isolation) refuses a write to a row changed since
      a transaction's snapshot with an error, where the conditional
      update below should find no row and report a conflict. */
   if(!isInsert && [externalAttributes count]>0){
    NSMutableArray *columns=[NSMutableArray array];

    for(NSAttributeDescription *attribute in externalAttributes)
     [columns addObject:quoted(columnOfProperty(attribute))];

    id<CDSQLResult> stored=[self execute:[NSString stringWithFormat:@"SELECT %@ FROM %@ WHERE \"Z_PK\" = %lld FOR UPDATE",[columns componentsJoinedByString:@", "],quoted(tableNameForEntity(entity)),primaryKey] parameters:nil error:error];
    NSUInteger      i;

    if(stored==nil)
     return NO;
    if([stored rowCount]>0)
     for(i=0;i<[externalAttributes count];i++)
      if(![stored isNullAtRow:0 column:i])
       [storedExternal setObject:[stored dataAtRow:0 column:i] forKey:[[externalAttributes objectAtIndex:i] name]];
   }

   if(![self _columns:names parameters:parameters ofObject:object storedExternal:storedExternal error:error])
    return NO;

   /* The SQL is the same for every row of the entity - the key, the
      entity and the version are parameters after the values - so it is
      made once, and the driver can prepare it once on the server. */
   NSUInteger count=[names count];

   if(!isInsert)
    /* Optimistic locking: when this store has read the row, the update is
       conditional on Z_OPT still being the version it read, so that a row
       changed by another client in the meantime is a reported conflict
       rather than a silent overwrite.  A row this store has never read
       carries no expectation and is written unconditionally. */
    expectedVersion=[_rowVersions objectForKey:[self _versionKeyForObjectID:[object objectID]]];

   NSString *variant=isInsert?@"insert":(expectedVersion!=nil)?@"update at version":@"update";
   NSString *sqlKey=[NSString stringWithFormat:@"%@ %@",variant,[entity name]];
   NSString *sql=[_rowSQL objectForKey:sqlKey];

   if(sql==nil){
    NSMutableArray *placeholders=[NSMutableArray arrayWithCapacity:count];
    NSUInteger      i;

    for(i=0;i<count;i++)
     [placeholders addObject:[NSString stringWithFormat:@"$%lu",(unsigned long)(i+1)]];

    if(isInsert){
     NSMutableArray *columns=[NSMutableArray arrayWithCapacity:count+3];

     for(NSString *name in names)
      [columns addObject:quoted(name)];
     [columns addObjectsFromArray:[NSArray arrayWithObjects:@"\"Z_PK\"",@"\"Z_ENT\"",@"\"Z_OPT\"",nil]];
     [placeholders addObject:[NSString stringWithFormat:@"$%lu",(unsigned long)(count+1)]];
     [placeholders addObject:[NSString stringWithFormat:@"$%lu",(unsigned long)(count+2)]];
     [placeholders addObject:[NSString stringWithFormat:@"$%lu",(unsigned long)(count+3)]];
     sql=[NSString stringWithFormat:@"INSERT INTO %@ (%@) VALUES (%@)",quoted(tableNameForEntity(entity)),[columns componentsJoinedByString:@", "],[placeholders componentsJoinedByString:@", "]];
    }
    else {
     NSMutableArray *assignments=[NSMutableArray arrayWithObject:@"\"Z_OPT\" = \"Z_OPT\" + 1"];

     for(i=0;i<count;i++)
      [assignments addObject:[NSString stringWithFormat:@"%@ = %@",quoted([names objectAtIndex:i]),[placeholders objectAtIndex:i]]];
     sql=[NSString stringWithFormat:@"UPDATE %@ SET %@ WHERE \"Z_PK\" = $%lu",quoted(tableNameForEntity(entity)),[assignments componentsJoinedByString:@", "],(unsigned long)(count+1)];
     if(expectedVersion!=nil)
      sql=[sql stringByAppendingFormat:@" AND \"Z_OPT\" = $%lu",(unsigned long)(count+2)];
    }
    if(_rowSQL==nil)
     _rowSQL=[[NSMutableDictionary alloc] init];
    [_rowSQL setObject:sql forKey:sqlKey];
   }

   [parameters addObject:[NSString stringWithFormat:@"%lld",primaryKey]];
   if(isInsert){
    [parameters addObject:[NSString stringWithFormat:@"%lld",[self _entityIDForEntity:entity]]];
    [parameters addObject:@"1"];
   }
   else if(expectedVersion!=nil)
    [parameters addObject:[NSString stringWithFormat:@"%llu",[expectedVersion unsignedLongLongValue]]];

   long long affected=0;

   if(![self preparedCommand:sql parameters:parameters affected:&affected error:error])
    return NO;

   if(!isInsert && expectedVersion!=nil && affected==0){
    if(conflict!=NULL)
     *conflict=[self _conflictForObject:object expectedVersion:[expectedVersion unsignedLongLongValue]];
    return NO;
   }

   /* The row now carries the next version. */
   if(isInsert)
    [_rowVersions setObject:[NSNumber numberWithUnsignedLongLong:1] forKey:[self _versionKeyForObjectID:[object objectID]]];
   else if(expectedVersion!=nil)
    [_rowVersions setObject:[NSNumber numberWithUnsignedLongLong:[expectedVersion unsignedLongLongValue]+1] forKey:[self _versionKeyForObjectID:[object objectID]]];

   /* To-many relationships are written by -_executeSaveRequest: after every
      row exists - an owner saved before its members would otherwise UPDATE
      rows that are not there yet. */
   return YES;
}

-(BOOL)_deleteRowForObject:(NSManagedObject *)object error:(NSError **)error {
   return [self _deleteRowWithEntity:[object entity]
                          primaryKey:primaryKeyFromReferenceObject([self referenceObjectForObjectID:[object objectID]])
                               error:error];
}

-(BOOL)_deleteRowWithEntity:(NSEntityDescription *)entity primaryKey:(long long)primaryKey error:(NSError **)error {
   return [self _deleteRowsWithEntity:entity primaryKeys:[NSArray arrayWithObject:[NSNumber numberWithLongLong:primaryKey]] error:error];
}

/* Rows of entity, by key, a few hundred to a statement rather than a few
   statements each: their join rows, what their external values are kept
   under (let go of when the request succeeds), and the rows. */
-(BOOL)_deleteRowsWithEntity:(NSEntityDescription *)entity primaryKeys:(NSArray *)primaryKeys error:(NSError **)error {
   NSDictionary   *properties=propertiesForEntityChain(entity);
   NSArray        *externalAttributes=[self _externalAttributesOfEntity:entity];
   NSMutableArray *joinSweeps=[NSMutableArray array];   /* table, column */
   NSUInteger      start;

   /* Join rows referencing the deleted rows: those where they are the
      relationship's owner are found through their own relationships,
      those where they are the destination of another entity's
      inverse-less to-many must be swept from that relationship's side. */
   for(NSString *name in properties){
    NSPropertyDescription *property=[properties objectForKey:name];

    if([property isKindOfClass:[NSRelationshipDescription class]] && relationshipUsesJoinTable((NSRelationshipDescription *)property)){
     NSDictionary *join=[self _joinSpecForRelationship:(NSRelationshipDescription *)property];

     [joinSweeps addObject:[NSArray arrayWithObjects:[join objectForKey:@"table"],[join objectForKey:@"ownerColumn"],nil]];
    }
   }
   for(NSEntityDescription *check in [self _storeEntities]){
    for(NSRelationshipDescription *relationship in [[check relationshipsByName] allValues]){
     if(!relationshipUsesJoinTable(relationship) || [relationship inverseRelationship]!=nil)
      continue;
     if(!entityIsKindOfEntity(entity,[relationship destinationEntity]) && !entityIsKindOfEntity([relationship destinationEntity],entity))
      continue;

     NSDictionary *join=[self _joinSpecForRelationship:relationship];

     [joinSweeps addObject:[NSArray arrayWithObjects:[join objectForKey:@"table"],[join objectForKey:@"destinationColumn"],nil]];
    }
   }

   for(start=0;start<[primaryKeys count];start+=500){
    NSArray  *chunk=[primaryKeys subarrayWithRange:NSMakeRange(start,MIN((NSUInteger)500,[primaryKeys count]-start))];
    NSString *keys=[chunk componentsJoinedByString:@", "];

    for(NSArray *sweep in joinSweeps)
     if(![self command:[NSString stringWithFormat:@"DELETE FROM %@ WHERE %@ IN (%@)",quoted([sweep objectAtIndex:0]),quoted([sweep objectAtIndex:1]),keys] parameters:nil error:error])
      return NO;

    if(![self _releaseExternalDataOfAttributes:externalAttributes entity:entity where:[NSString stringWithFormat:@"\"Z_PK\" IN (%@)",keys] error:error])
     return NO;

    if(![self command:[NSString stringWithFormat:@"DELETE FROM %@ WHERE \"Z_PK\" IN (%@)",quoted(tableNameForEntity(entity)),keys] parameters:nil error:error])
     return NO;

    for(NSNumber *primaryKey in chunk)
     [_rowVersions removeObjectForKey:[NSString stringWithFormat:@"%@/%lld",tableNameForEntity(entity),[primaryKey longLongValue]]];
   }
   return YES;
}

/* objects' rows, an entity's at once. */
-(BOOL)_deleteRowsForObjects:(NSArray *)objects error:(NSError **)error {
   NSMutableArray *objectIDs=[NSMutableArray arrayWithCapacity:[objects count]];

   for(NSManagedObject *object in objects)
    [objectIDs addObject:[object objectID]];
   return [self _deleteRowsForObjectIDs:objectIDs error:error];
}

-(BOOL)_deleteRowsForObjectIDs:(NSArray *)objectIDs error:(NSError **)error {
   NSMutableDictionary *byEntity=[NSMutableDictionary dictionary];
   NSMutableArray      *entities=[NSMutableArray array];

   for(NSManagedObjectID *objectID in objectIDs){
    NSMutableArray *keys=[byEntity objectForKey:[[objectID entity] name]];

    if(keys==nil){
     keys=[NSMutableArray array];
     [byEntity setObject:keys forKey:[[objectID entity] name]];
     [entities addObject:[objectID entity]];
    }
    [keys addObject:[NSNumber numberWithLongLong:primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID])]];
   }
   for(NSEntityDescription *entity in entities)
    if(![self _deleteRowsWithEntity:entity primaryKeys:[byEntity objectForKey:[entity name]] error:error])
     return NO;
   return YES;
}

-(id)_executeSaveRequest:(NSSaveChangesRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   if(![self command:@"BEGIN" parameters:nil error:error])
    return nil;

   if(![self _insertRowsForObjects:[[request insertedObjects] allObjects] error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   /* Every stale update is collected rather than the first one reported, so
      that the caller (or a merge policy) sees the whole picture. */
   NSMutableArray *conflicts=[NSMutableArray array];
   NSMutableArray *oneByOne=[NSMutableArray array];

   if(![self _updateRowsForObjects:[[request updatedObjects] allObjects] leaving:oneByOne error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   for(NSManagedObject *object in oneByOne){
    NSMergeConflict *conflict=nil;

    if(![self _writeRowForObject:object isInsert:NO conflict:&conflict error:error]){
     if(conflict==nil){
      [self command:@"ROLLBACK" parameters:nil error:NULL];
      return nil;
     }
     [conflicts addObject:conflict];
    }
   }

   if([conflicts count]>0){
    [self command:@"ROLLBACK" parameters:nil error:NULL];

    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain
                                code:NSPersistentStoreSaveConflictsError
                            userInfo:[NSDictionary dictionaryWithObjectsAndKeys:
                                         conflicts,NSPersistentStoreSaveConflictsErrorKey,
                                         @"The row was changed by another client since this store read it.",NSLocalizedDescriptionKey,
                                         nil]];
    return nil;
   }

   /* Every row exists now; write join rows and ordered positions. */
   for(NSManagedObject *object in [request insertedObjects]){
    if(![self _writeToManyRelationshipsForObject:object error:error]){
     [self command:@"ROLLBACK" parameters:nil error:NULL];
     return nil;
    }
   }

   for(NSManagedObject *object in [request updatedObjects]){
    if(![self _writeToManyRelationshipsForObject:object error:error]){
     [self command:@"ROLLBACK" parameters:nil error:NULL];
     return nil;
    }
   }

   /* Tombstones read the row's current values, so they are taken before
      the rows go. */
   NSMutableArray *deletedIDs=[NSMutableArray array];

   for(NSManagedObject *object in [request deletedObjects])
    [deletedIDs addObject:[object objectID]];

   NSDictionary *tombstones=[self _tombstonesForObjectIDs:deletedIDs];

   if(![self _recordHistoryForInserted:[request insertedObjects]
                               updated:[request updatedObjects]
                               deleted:[request deletedObjects]
                            tombstones:tombstones
                               context:context
                                 error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   if(![self _deleteRowsForObjects:[[request deletedObjects] allObjects] error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   if(![self _writeMetadata:[self metadata] error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   if(![self command:@"COMMIT" parameters:nil error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   if([[request insertedObjects] count]+[[request updatedObjects] count]+[[request deletedObjects] count]>0)
    [self _postRemoteChangeNotificationIfEnabled];

   return [NSArray array];
}

/* ------------------------------------------------------------------ */
#pragma mark - Batch requests
/* ------------------------------------------------------------------ */

/* Batch requests run straight against the database: no NSManagedObjects are
   materialized, no validation or delete rules run (beyond this store's own
   join-table cleanup), and loaded contexts are not notified. */

-(NSEntityDescription *)_batchEntityForName:(NSString *)name entity:(NSEntityDescription *)entity error:(NSError **)error {
   if(entity!=nil)
    return entity;

   NSEntityDescription *named=[[[[self persistentStoreCoordinator] managedObjectModel] entitiesByName] objectForKey:name];

   if(named==nil && error!=NULL)
    *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"batch request: no entity named '%@' in this model",name] forKey:NSLocalizedDescriptionKey]];

   return named;
}

/* The rows a batch update or delete applies to.  A predicate that does not
   translate to SQL is evaluated here instead, against each candidate row's
   stored values - the same fallback the fetch path uses, and the reason a
   batch request never silently applies to the wrong rows. */
-(NSArray *)_batchTargetObjectIDsForEntity:(NSEntityDescription *)entity predicate:(NSPredicate *)predicate includesSubentities:(BOOL)includesSubentities error:(NSError **)error {
   NSMutableArray *bindings=[NSMutableArray array];
   NSString       *whereSQL=nil;
   BOOL            predicateInSQL=YES;

   if(predicate!=nil){
    whereSQL=[self _translatePredicate:predicate entity:entity bindings:bindings];
    predicateInSQL=(whereSQL!=nil);

    if(!predicateInSQL)
     [bindings removeAllObjects];

    NSString *spatial=predicateInSQL?[self _spatialConditionForPredicate:predicate entity:entity]:nil;

    if(spatial!=nil)
     whereSQL=[NSString stringWithFormat:@"%@ AND (%@)",spatial,whereSQL];
   }

   NSArray *objectIDs=[self _fetchObjectIDsForEntity:entity includesSubentities:includesSubentities whereSQL:whereSQL bindings:bindings orderBySQL:nil joins:nil fetchLimit:0 fetchOffset:0 error:error];

   if(objectIDs==nil || predicateInSQL)
    return objectIDs;

   NSMutableArray *result=[NSMutableArray array];

   for(NSManagedObjectID *objectID in objectIDs){
    NSIncrementalStoreNode *node=[self _newNodeForObjectID:objectID error:error];

    if(node==nil)
     return nil;

    NSMutableDictionary *row=[NSMutableDictionary dictionary];
    NSDictionary        *attributes=[[objectID entity] attributesByName];

    for(NSString *name in attributes){
     id value=[node valueForPropertyDescription:[attributes objectForKey:name]];

     if(value!=nil && value!=[NSNull null])
      [row setObject:value forKey:name];
    }
    [node release];

    BOOL matches=NO;

    @try {
     matches=[predicate evaluateWithObject:row];
    } @catch(NSException *exception){
     matches=NO;
    }

    if(matches)
     [result addObject:objectID];
   }

   return result;
}

-(id)_executeBatchInsertRequest:(NSBatchInsertRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   NSEntityDescription *entity=[self _batchEntityForName:[request entityName] entity:[request entity] error:error];

   if(entity==nil)
    return nil;

   NSMutableArray *rows=[NSMutableArray array];

   if([request dictionaryHandler]!=NULL){
    BOOL (^handler)(NSMutableDictionary *)=[request dictionaryHandler];

    for(;;){
     NSMutableDictionary *row=[NSMutableDictionary dictionary];

     /* YES means "done"; that final dictionary is not inserted. */
     if(handler(row))
      break;

     [rows addObject:row];
    }
   }
   else if([request objectsToInsert]!=nil)
    [rows addObjectsFromArray:[request objectsToInsert]];

   NSDictionary *properties=columnPropertiesForEntityChain(entity);

   if(![self command:@"BEGIN" parameters:nil error:error])
    return nil;

   NSMutableArray *insertedIDs=[NSMutableArray array];
   /* Every row's key at once: a block of the entity's key space. */
   long long       nextKey=([rows count]>0)?[self _reservePrimaryKeys:(long long)[rows count] forEntity:entity error:error]:1;

   if(nextKey==0){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   for(NSDictionary *row in rows){
    long long primaryKey=nextKey++;

    NSMutableArray *columns=[NSMutableArray arrayWithObjects:@"\"Z_PK\"",@"\"Z_ENT\"",@"\"Z_OPT\"",nil];
    NSMutableArray *placeholders=[NSMutableArray arrayWithObjects:
                                     [NSString stringWithFormat:@"%lld",primaryKey],
                                     [NSString stringWithFormat:@"%lld",[self _entityIDForEntity:entity]],
                                     @"1",
                                     nil];
    NSMutableArray *parameters=[NSMutableArray array];

    for(NSString *name in [[properties allKeys] sortedArrayUsingSelector:@selector(compare:)]){
     NSPropertyDescription *property=[properties objectForKey:name];

     if(![property isKindOfClass:[NSAttributeDescription class]])
      continue;   /* relationships cannot be batch inserted */

     NSAttributeDescription *attribute=(NSAttributeDescription *)property;

     if(generatedColumnSourceName(attribute,entity)!=nil)
      continue;   /* computed by PostgreSQL */

     id value;

     if(isCompositeLeafKey(name)){
      /* A composite's element, from the composite's dictionary; as for a
         new object, a composite has no value unless given one, its
         elements' defaults notwithstanding. */
      NSRange dot=[name rangeOfString:@"."];
      id      composite=[row objectForKey:[name substringToIndex:dot.location]];

      value=[composite isKindOfClass:[NSDictionary class]]?[composite valueForKeyPath:[name substringFromIndex:NSMaxRange(dot)]]:nil;
     }
     else
      value=[row objectForKey:name];

     if(value==nil && !isCompositeLeafKey(name))
      value=[attribute defaultValue];
     if(value==nil)
      continue;

     /* Each row its own, as a save would write it. */
     if(attributeStoresExternally(attribute) && !isCompositeLeafKey(name) && value!=[NSNull null] &&
        (value=[self _storedExternalValue:value error:error])==nil){
      [self command:@"ROLLBACK" parameters:nil error:NULL];
      return nil;
     }

     id text=(value==[NSNull null])?nil:textParameterForAttribute(attribute,value);

     [columns addObject:quoted(columnOf(entity,name))];
     [parameters addObject:(text!=nil)?(id)text:(id)[NSNull null]];
     [placeholders addObject:[NSString stringWithFormat:@"$%lu",(unsigned long)[parameters count]]];
    }

    NSString *sql=[NSString stringWithFormat:@"INSERT INTO %@ (%@) VALUES (%@)",quoted(tableNameForEntity(entity)),[columns componentsJoinedByString:@", "],[placeholders componentsJoinedByString:@", "]];

    if(![self command:sql parameters:parameters error:error]){
     [self command:@"ROLLBACK" parameters:nil error:NULL];
     return nil;
    }

    [insertedIDs addObject:[[self newObjectIDForEntity:entity referenceObject:referenceObjectForPrimaryKey(primaryKey)] autorelease]];
   }

   if(![self _recordHistoryForObjectIDs:insertedIDs
                                   type:NSPersistentHistoryChangeTypeInsert
                             tombstones:nil
                                context:context
                                  error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   if(![self _writeMetadata:[self metadata] error:error] || ![self command:@"COMMIT" parameters:nil error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   if([insertedIDs count]>0)
    [self _postRemoteChangeNotificationIfEnabled];

   switch([request resultType]){
    case NSBatchInsertRequestResultTypeObjectIDs:
     return [[[CDBatchInsertResult alloc] initWithValue:insertedIDs type:NSBatchInsertRequestResultTypeObjectIDs] autorelease];
    case NSBatchInsertRequestResultTypeCount:
     return [[[CDBatchInsertResult alloc] initWithValue:[NSNumber numberWithUnsignedInteger:[insertedIDs count]] type:NSBatchInsertRequestResultTypeCount] autorelease];
    default:
     return [[[CDBatchInsertResult alloc] initWithValue:[NSNumber numberWithBool:YES] type:NSBatchInsertRequestResultTypeStatusOnly] autorelease];
   }
}

-(id)_executeBatchUpdateRequest:(NSBatchUpdateRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   NSEntityDescription *entity=[self _batchEntityForName:[request entityName] entity:[request entity] error:error];

   if(entity==nil)
    return nil;

   NSArray *targetIDs=[self _batchTargetObjectIDsForEntity:entity predicate:[request predicate] includesSubentities:[request includesSubentities] error:error];

   if(targetIDs==nil)
    return nil;

   NSDictionary   *properties=propertiesForEntityChain(entity);
   NSDictionary   *updates=[request propertiesToUpdate];
   NSMutableArray *assignments=[NSMutableArray arrayWithObject:@"\"Z_OPT\" = \"Z_OPT\" + 1"];
   NSMutableArray *parameters=[NSMutableArray array];
   NSMapTable     *externalUpdates=[NSMapTable strongToStrongObjectsMapTable];

   for(id key in updates){
    NSString              *name=[key isKindOfClass:[NSPropertyDescription class]]?[(NSPropertyDescription *)key name]:(NSString *)key;
    NSPropertyDescription *property=[properties objectForKey:name];

    if(![property isKindOfClass:[NSAttributeDescription class]]){
     if(error!=NULL)
      *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"batch update: '%@' is not an attribute of %@",name,[entity name]] forKey:NSLocalizedDescriptionKey]];
     return nil;
    }

    id value=[updates objectForKey:key];

    if([value isKindOfClass:[NSExpression class]])
     value=[(NSExpression *)value expressionValueWithObject:nil context:nil];

    /* Written row by row below: no two rows may share what a value is
       kept under. */
    if(attributeStoresExternally(property)){
     [externalUpdates setObject:(value!=nil)?value:(id)[NSNull null] forKey:property];
     continue;
    }

    id text=(value==nil || value==[NSNull null])?nil:textParameterForAttribute((NSAttributeDescription *)property,value);

    [parameters addObject:(text!=nil)?(id)text:(id)[NSNull null]];
    [assignments addObject:[NSString stringWithFormat:@"%@ = $%lu",quoted(columnOf(entity,name)),(unsigned long)[parameters count]]];
   }

   if(![self command:@"BEGIN" parameters:nil error:error])
    return nil;

   /* The key list is chunked so that a batch over a very large table does
      not build one enormous statement. */
   NSUInteger chunkStart,total=[targetIDs count];

   for(chunkStart=0;chunkStart<total;chunkStart+=500){
    NSRange         range=NSMakeRange(chunkStart,MIN((NSUInteger)500,total-chunkStart));
    NSMutableArray *keys=[NSMutableArray array];

    for(NSManagedObjectID *objectID in [targetIDs subarrayWithRange:range])
     [keys addObject:[NSString stringWithFormat:@"%lld",primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID])]];

    NSString *sql=[NSString stringWithFormat:@"UPDATE %@ SET %@ WHERE \"Z_PK\" IN (%@)",quoted(tableNameForEntity(entity)),[assignments componentsJoinedByString:@", "],[keys componentsJoinedByString:@", "]];

    if(![self command:sql parameters:parameters error:error]){
     [self command:@"ROLLBACK" parameters:nil error:NULL];
     return nil;
    }

    /* The external values: what the chunk's were kept under goes when the
       request succeeds, and each row is given the value of its own. */
    for(NSAttributeDescription *attribute in externalUpdates){
     id value=[externalUpdates objectForKey:attribute];

     if(![self _releaseExternalDataOfAttributes:[NSArray arrayWithObject:attribute] entity:entity
                                          where:[NSString stringWithFormat:@"\"Z_PK\" IN (%@)",[keys componentsJoinedByString:@", "]] error:error]){
      [self command:@"ROLLBACK" parameters:nil error:NULL];
      return nil;
     }
     for(NSString *key in keys){
      NSData *stored=(value==[NSNull null])?nil:[self _storedExternalValue:value error:error];

      if((value!=[NSNull null] && stored==nil) ||
         ![self command:[NSString stringWithFormat:@"UPDATE %@ SET %@ = $1 WHERE \"Z_PK\" = %@",quoted(tableNameForEntity(entity)),quoted(columnOfProperty(attribute)),key]
             parameters:[NSArray arrayWithObject:(stored!=nil)?parameterFromData(stored):(id)[NSNull null]] error:error]){
       [self command:@"ROLLBACK" parameters:nil error:NULL];
       return nil;
      }
     }
    }
   }

   if(![self _recordHistoryForObjectIDs:targetIDs
                                   type:NSPersistentHistoryChangeTypeUpdate
                             tombstones:nil
                                context:context
                                  error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   if(![self _writeMetadata:[self metadata] error:error] || ![self command:@"COMMIT" parameters:nil error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   if(total>0)
    [self _postRemoteChangeNotificationIfEnabled];

   switch([request resultType]){
    case NSUpdatedObjectIDsResultType:
     return [[[CDBatchUpdateResult alloc] initWithValue:targetIDs type:NSUpdatedObjectIDsResultType] autorelease];
    case NSUpdatedObjectsCountResultType:
     return [[[CDBatchUpdateResult alloc] initWithValue:[NSNumber numberWithUnsignedInteger:total] type:NSUpdatedObjectsCountResultType] autorelease];
    default:
     return [[[CDBatchUpdateResult alloc] initWithValue:[NSNumber numberWithBool:YES] type:NSStatusOnlyResultType] autorelease];
   }
}

-(id)_executeBatchDeleteRequest:(NSBatchDeleteRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   NSFetchRequest      *fetch=[request fetchRequest];
   NSEntityDescription *entity=(fetch!=nil)?[self _entityForFetchRequest:fetch]:nil;

   if(entity==nil){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:@"batch delete: the fetch request has no entity" forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   /* An ID-based request (initWithObjectIDs:) arrives as a fetch request
      whose predicate is SELF IN <the ids>, which the translator turns into
      a primary key list. */
   NSArray *targetIDs=[self _batchTargetObjectIDsForEntity:entity predicate:[fetch predicate] includesSubentities:[fetch includesSubentities] error:error];

   if(targetIDs==nil)
    return nil;

   if(![self command:@"BEGIN" parameters:nil error:error])
    return nil;

   /* Read before the rows go, as in a save. */
   NSDictionary *tombstones=[self _tombstonesForObjectIDs:targetIDs];

   if(![self _recordHistoryForObjectIDs:targetIDs
                                   type:NSPersistentHistoryChangeTypeDelete
                             tombstones:tombstones
                                context:context
                                  error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   if(![self _deleteRowsForObjectIDs:targetIDs error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   if(![self _writeMetadata:[self metadata] error:error] || ![self command:@"COMMIT" parameters:nil error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   if([targetIDs count]>0)
    [self _postRemoteChangeNotificationIfEnabled];

   switch([request resultType]){
    case NSBatchDeleteResultTypeObjectIDs:
     return [[[CDBatchDeleteResult alloc] initWithValue:targetIDs type:NSBatchDeleteResultTypeObjectIDs] autorelease];
    case NSBatchDeleteResultTypeCount:
     return [[[CDBatchDeleteResult alloc] initWithValue:[NSNumber numberWithUnsignedInteger:[targetIDs count]] type:NSBatchDeleteResultTypeCount] autorelease];
    default:
     return [[[CDBatchDeleteResult alloc] initWithValue:[NSNumber numberWithBool:YES] type:NSBatchDeleteResultTypeStatusOnly] autorelease];
   }
}

/* -- External binary data ------------------------------------------- */

-(id<CDExternalDataStore>)_externalDataStore {
   if(_externalDataStore==nil){
    id given=[[self options] objectForKey:@"CDExternalDataStoreOption"];

    if([given conformsToProtocol:@protocol(CDExternalDataStore)])
     _externalDataStore=[given retain];
   }
   return _externalDataStore;
}

/* What is stored for value of an attribute that allows external storage:
   the bytes in the row, or the name they are kept under elsewhere. */
-(NSData *)_storedExternalValue:(NSData *)value error:(NSError **)error {
   id<CDExternalDataStore> external=[self _externalDataStore];
   NSMutableData          *stored;
   uint8_t                 marker;

   if(external==nil || [value length]<=CDExternalDataThreshold){
    marker=CDExternalMarkerInline;
    stored=[NSMutableData dataWithCapacity:[value length]+1];
    [stored appendBytes:&marker length:1];
    [stored appendData:value];
    return stored;
   }

   NSString *name=[[NSUUID UUID] UUIDString];

   if([value respondsToSelector:@selector(externalDataStore)] && [value externalDataStore]==external &&
      [external respondsToSelector:@selector(copyDataNamed:toName:error:)]){
    if(![external copyDataNamed:[value externalDataName] toName:name error:error])
     return nil;
   }
   else if(![external writeData:value named:name error:error])
    return nil;
   [_externalDataWritten addObject:name];

   marker=CDExternalMarkerReference;
   stored=[NSMutableData dataWithBytes:&marker length:1];
   [stored appendData:[name dataUsingEncoding:NSASCIIStringEncoding]];
   [stored appendBytes:"" length:1];
   return stored;
}

/* The value stored bytes stand for.  Bytes with no marker are a value
   stored before the attribute allowed external storage. */
-(NSData *)_valueOfStoredExternalData:(NSData *)stored {
   NSString *name=externalReferenceName(stored);

   if(name!=nil){
    id<CDExternalDataStore> external=[self _externalDataStore];

    if(external==nil)
     NSLog(@"%@: a value is kept under %@ elsewhere, but the store was given no CDExternalDataStoreOption",[self type],name);
    return [external dataNamed:name];
   }
   if([stored length]>0 && ((const uint8_t *)[stored bytes])[0]==CDExternalMarkerInline)
    return [stored subdataWithRange:NSMakeRange(1,[stored length]-1)];
   return stored;
}

/* The attributes of entity, and of its subentities, that allow external
   storage. */
-(NSArray *)_externalAttributesOfEntity:(NSEntityDescription *)entity {
   NSMutableDictionary *properties=[NSMutableDictionary dictionary];
   NSMutableArray      *result=[NSMutableArray array];

   collectPropertiesOfEntityChain(entity,properties);
   collectPropertiesOfEntitySubtree(entity,properties);
   for(NSPropertyDescription *property in [properties allValues])
    if(attributeStoresExternally(property))
     [result addObject:property];
   return result;
}

/* The names the rows of entity's table that whereSQL picks keep their
   values under, let go of when the request succeeds: the rows are being
   deleted, or these values written over. */
-(BOOL)_releaseExternalDataOfAttributes:(NSArray *)attributes entity:(NSEntityDescription *)entity where:(NSString *)whereSQL error:(NSError **)error {
   if([attributes count]==0 || [self _externalDataStore]==nil)
    return YES;

   NSMutableArray *columns=[NSMutableArray array];

   for(NSAttributeDescription *attribute in attributes)
    [columns addObject:quoted(columnOfProperty(attribute))];

   /* Locking, as the row writer's read is, and for the same reasons. */
   id<CDSQLResult> result=[self execute:[NSString stringWithFormat:@"SELECT %@ FROM %@ WHERE %@ FOR UPDATE",[columns componentsJoinedByString:@", "],quoted(tableNameForEntity(entity)),whereSQL] parameters:nil error:error];
   int             row,column;

   if(result==nil)
    return NO;
   for(row=0;row<(int)[result rowCount];row++)
    for(column=0;column<(int)[columns count];column++)
     if(![result isNullAtRow:row column:column]){
      NSString *name=externalReferenceName([result dataAtRow:row column:column]);

      if(name!=nil)
       [_externalDataReleased addObject:name];
     }
   return YES;
}

/* The columns of the Binary Data attributes of this store's entities, by
   "TABLE.COLUMN", and of those which allow external storage. */
-(void)_binaryColumns:(NSMutableDictionary *)binary external:(NSMutableSet *)external {
   for(NSEntityDescription *entity in [self _storeEntities])
    for(NSPropertyDescription *property in [propertiesForEntityChain(entity) allValues]){
     if(![property isKindOfClass:[NSAttributeDescription class]] || [(NSAttributeDescription *)property attributeType]!=NSBinaryDataAttributeType)
      continue;

     NSString *column=[NSString stringWithFormat:@"%@.%@",tableNameForEntity(entity),columnOf(entity,[property name])];

     [binary setObject:property forKey:column];
     if(attributeStoresExternally(property))
      [external addObject:column];
    }
}

/* The values of the columns whose attributes have come to allow external
   storage, or no longer do, brought into the format the model now asks
   for: given a byte in front (and, if large and the store has an external
   data store, put there), or given back as they were (and what they were
   kept under let go of).  A schema migration that turns the option on or
   off leaves a column's values as they are; this follows it, on every
   open, in the opening transaction.  A store with no record yet is one no
   column of which is in the format. */
-(BOOL)_convertExternalColumnsWithError:(NSError **)error {
   NSMutableDictionary *binary=[NSMutableDictionary dictionary];
   NSMutableSet        *external=[NSMutableSet set];
   NSSet               *recorded=[NSSet setWithArray:[[self metadata] objectForKey:CDSQLExternalColumnsKey]];

   [self _binaryColumns:binary external:external];
   if([external isEqualToSet:recorded] || [self isReadOnly])
    return YES;

   if(_externalDataWritten==nil){
    _externalDataWritten=[[NSMutableArray alloc] init];
    _externalDataReleased=[[NSMutableArray alloc] init];
   }

   NSMutableSet *changed=[NSMutableSet setWithSet:external];

   [changed unionSet:recorded];
   [changed minusSet:[external objectsPassingTest:^BOOL(id column,BOOL *stop){ return [recorded containsObject:column]; }]];

   for(NSString *column in [[changed allObjects] sortedArrayUsingSelector:@selector(compare:)]){
    BOOL      into=[external containsObject:column];
    NSArray  *parts=[column componentsSeparatedByString:@"."];
    NSString *table=quoted([parts objectAtIndex:0]),*name=quoted([parts objectAtIndex:1]);

    if([binary objectForKey:column]==nil)
     continue;   /* the attribute is gone, and its column with it */

    id<CDSQLResult> rows=[self execute:[NSString stringWithFormat:@"SELECT \"Z_PK\", %@ FROM %@ WHERE %@ IS NOT NULL",name,table,name] parameters:nil error:error];
    int             row;

    if(rows==nil)
     return NO;
    for(row=0;row<(int)[rows rowCount];row++){
     NSData *stored=[rows dataAtRow:row column:1];
     NSData *converted;

     if(into)
      converted=[self _storedExternalValue:stored error:error];
     else {
      NSData *value=[self _valueOfStoredExternalData:stored];

      if(externalReferenceName(stored)!=nil)
       [_externalDataReleased addObject:externalReferenceName(stored)];
      converted=(value!=nil)?[NSData dataWithBytes:[value bytes] length:[value length]]:nil;
     }
     if(converted==nil){
      if(error!=NULL && *error==nil)
       *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"a value of %@ could not be moved out of external storage",column] forKey:NSLocalizedDescriptionKey]];
      return NO;
     }
     if(![self command:[NSString stringWithFormat:@"UPDATE %@ SET %@ = $1 WHERE \"Z_PK\" = %lld",table,name,[rows longLongAtRow:row column:0]]
            parameters:[NSArray arrayWithObject:parameterFromData(converted)] error:error])
      return NO;
    }
   }

   NSMutableDictionary *metadata=[NSMutableDictionary dictionaryWithDictionary:[self metadata]];

   [metadata setObject:[[external allObjects] sortedArrayUsingSelector:@selector(compare:)] forKey:CDSQLExternalColumnsKey];
   [super setMetadata:metadata];
   return [self _writeMetadata:metadata error:error];
}

/* The columns of this store's array attributes, "TABLE.COLUMN" -> their
   element type's name; and, into transformable, the columns of all its
   Transformable attributes, arrays or not, -> the attribute. */
-(NSDictionary *)_arrayColumns:(NSMutableDictionary *)transformable {
   NSMutableDictionary *arrays=[NSMutableDictionary dictionary];

   for(NSEntityDescription *entity in [self _storeEntities])
    for(NSPropertyDescription *property in [propertiesForEntityChain(entity) allValues]){
     if(![property isKindOfClass:[NSAttributeDescription class]] || [(NSAttributeDescription *)property attributeType]!=NSTransformableAttributeType)
      continue;

     NSString *column=[NSString stringWithFormat:@"%@.%@",tableNameForEntity(entity),columnOf(entity,[property name])];

     [transformable setObject:property forKey:column];
     if(arrayElementType(property)!=NSUndefinedAttributeType)
      [arrays setObject:[[property userInfo] objectForKey:CDArrayElementTypeKey] forKey:column];
    }
   return arrays;
}

static NSError *arrayConversionError(NSInteger code,NSString *reason){
   return [NSError errorWithDomain:NSCocoaErrorDomain code:code userInfo:[NSDictionary dictionaryWithObject:reason forKey:NSLocalizedDescriptionKey]];
}

/* The columns of Transformable attributes brought into the form the model
   asks for: an archive becoming the JSON of an array of values when the
   attribute is marked as one, the JSON becoming an archive again when the
   mark is taken away, and an array's JSON rewritten when its element type
   changes.  The mark is userInfo, which no version hash covers, so this is
   checked on every open, as the external storage format is; but it
   changes what the database holds, so it is done only when the options
   allow migrating the schema, and the store is refused otherwise.  The
   values cannot be converted by the database, being keyed archives, so
   each row is read and written again, into a new column that then takes
   the old one's place. */
-(BOOL)_convertArrayColumnsWithError:(NSError **)error {
   NSMutableDictionary *transformable=[NSMutableDictionary dictionary];
   NSDictionary        *arrays=[self _arrayColumns:transformable];
   NSDictionary        *recorded=[[self metadata] objectForKey:CDSQLArrayColumnsKey];
   NSString            *arrayType=[self introspectedTypeForColumnType:[self arrayColumnType]];
   NSMutableDictionary *tableColumns=[NSMutableDictionary dictionary];
   NSMutableArray      *work=[NSMutableArray array];

   if(![recorded isKindOfClass:[NSDictionary class]])
    recorded=[NSDictionary dictionary];

   for(NSString *column in [[transformable allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    NSArray      *parts=[column componentsSeparatedByString:@"."];
    NSString     *table=[parts objectAtIndex:0];
    NSDictionary *actual=[tableColumns objectForKey:table];

    if(actual==nil){
     actual=[self _columnTypesForTable:table generated:nil]?:[NSDictionary dictionary];
     [tableColumns setObject:actual forKey:table];
    }

    NSString *actualType=[actual objectForKey:[parts objectAtIndex:1]];

    if(actualType==nil)
     continue;

    BOOL            holdsJSON=[actualType isEqualToString:arrayType];
    NSAttributeType elementType=arrayElementType([transformable objectForKey:column]);
    NSAttributeType recordedType=arrayElementTypeNamed([recorded objectForKey:column]);

    if(elementType!=NSUndefinedAttributeType ? (!holdsJSON || (recordedType!=NSUndefinedAttributeType && recordedType!=elementType)) : holdsJSON)
     [work addObject:column];
   }

   if([work count]==0){
    if([arrays isEqualToDictionary:recorded] || [self isReadOnly])
     return YES;

    NSMutableDictionary *metadata=[NSMutableDictionary dictionaryWithDictionary:[self metadata]];

    [metadata setObject:arrays forKey:CDSQLArrayColumnsKey];
    [super setMetadata:metadata];
    return [self _writeMetadata:metadata error:error];
   }

   id migrateOption=[[self options] objectForKey:CDSQLStoreMigrateSchemaOption];

   if([self isReadOnly] || !([migrateOption respondsToSelector:@selector(boolValue)] && [migrateOption boolValue])){
    if(error!=NULL)
     *error=arrayConversionError(NSPersistentStoreIncompatibleVersionHashError,
                                 [NSString stringWithFormat:@"The model marks %@ differently as arrays of values than the store holds them.  Pass CDSQLStoreMigrateSchemaOption to convert them in place.",[work componentsJoinedByString:@", "]]);
    return NO;
   }

   for(NSString *column in work){
    NSArray                *parts=[column componentsSeparatedByString:@"."];
    NSString               *table=[parts objectAtIndex:0],*name=[parts objectAtIndex:1];
    NSString               *converted=[NSString stringWithFormat:@"%@_CDNEW",name];
    NSAttributeDescription *attribute=[transformable objectForKey:column];
    NSAttributeType         elementType=arrayElementType(attribute);
    NSAttributeType         fromType=arrayElementTypeNamed([recorded objectForKey:column]);
    BOOL                    fromJSON=[[[tableColumns objectForKey:table] objectForKey:name] isEqualToString:arrayType];
    NSString               *newType=(elementType!=NSUndefinedAttributeType)?[self arrayColumnType]:[self columnTypeForAttributeType:NSTransformableAttributeType];

    if(fromType==NSUndefinedAttributeType)
     fromType=NSStringAttributeType;

    if(![self _command:[NSString stringWithFormat:@"ALTER TABLE %@ ADD COLUMN %@ %@",quoted(table),quoted(converted),newType] parameters:nil error:error])
     return NO;

    id<CDSQLResult> rows=[self execute:[NSString stringWithFormat:@"SELECT \"Z_PK\", %@ FROM %@ WHERE %@ IS NOT NULL",quoted(name),quoted(table),quoted(name)] parameters:nil error:error];
    int             row;

    if(rows==nil)
     return NO;

    for(row=0;row<(int)[rows rowCount];row++){
     id value=fromJSON?arrayValueFromJSON([rows stringAtRow:row column:1],fromType)
                      :transformableValueFromData(attribute,[rows dataAtRow:row column:1]);
     id parameter=nil;

     if(value!=nil)
      parameter=(elementType!=NSUndefinedAttributeType)?(id)JSONFromArrayValue(value,elementType):(id)dataFromTransformableValue(attribute,value);

     if(parameter==nil){
      if(error!=NULL)
       *error=arrayConversionError(NSPersistentStoreIncompatibleSchemaError,
                                   [NSString stringWithFormat:@"The value of %@ in row %lld cannot be converted to %@.",column,[rows longLongAtRow:row column:0],
                                       (elementType!=NSUndefinedAttributeType)?[NSString stringWithFormat:@"an array of %@ values",[[attribute userInfo] objectForKey:CDArrayElementTypeKey]]:@"an archive"]);
      return NO;
     }

     if(![self command:[NSString stringWithFormat:@"UPDATE %@ SET %@ = $1 WHERE \"Z_PK\" = %lld",quoted(table),quoted(converted),[rows longLongAtRow:row column:0]]
            parameters:[NSArray arrayWithObject:parameter] error:error])
      return NO;
    }

    if(![self _command:[NSString stringWithFormat:@"ALTER TABLE %@ DROP COLUMN %@",quoted(table),quoted(name)] parameters:nil error:error] ||
       ![self command:[self renameColumnSQLForTable:table from:converted definition:[NSString stringWithFormat:@"%@ %@",quoted(name),newType]] parameters:nil error:error])
     return NO;
   }

   NSMutableDictionary *metadata=[NSMutableDictionary dictionaryWithDictionary:[self metadata]];

   [metadata setObject:arrays forKey:CDSQLArrayColumnsKey];
   [super setMetadata:metadata];
   return [self _writeMetadata:metadata error:error];
}

/* After a write request: what it wrote goes if it failed, and what it let
   go of goes if it succeeded. */
-(void)_finishExternalDataOfRequestSucceeding:(BOOL)succeeded {
   id<CDExternalDataStore> external=[self _externalDataStore];

   for(NSString *name in (succeeded?_externalDataReleased:_externalDataWritten))
    [external removeDataNamed:name error:NULL];
   [_externalDataWritten removeAllObjects];
   [_externalDataReleased removeAllObjects];
}

-(id)executeRequest:(NSPersistentStoreRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   if([request requestType]==NSFetchRequestType)
    return [self _executeRequest:request withContext:context error:error];

   /* A write: rows read ahead before it may be old now. */
   _writeGeneration++;

   if(_externalDataWritten==nil){
    _externalDataWritten=[[NSMutableArray alloc] init];
    _externalDataReleased=[[NSMutableArray alloc] init];
   }

   id result=[self _executeRequest:request withContext:context error:error];

   [self _finishExternalDataOfRequestSucceeding:(result!=nil)];
   return result;
}

-(id)_executeRequest:(NSPersistentStoreRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   switch([request requestType]){

    case NSFetchRequestType:
     return [self _executeFetchRequest:(NSFetchRequest *)request withContext:context error:error];

    case NSSaveRequestType:
     return [self _executeSaveRequest:(NSSaveChangesRequest *)request withContext:context error:error];

    case NSBatchInsertRequestType:
     return [self _executeBatchInsertRequest:(NSBatchInsertRequest *)request withContext:context error:error];

    case NSBatchUpdateRequestType:
     return [self _executeBatchUpdateRequest:(NSBatchUpdateRequest *)request withContext:context error:error];

    case NSBatchDeleteRequestType:
     return [self _executeBatchDeleteRequest:(NSBatchDeleteRequest *)request withContext:context error:error];

    default:
     break;
   }

   /* Dispatched by class rather than by requestType: Apple does not publish
      an enum case for history at all (its requests answer 8, where this
      framework's answer 9), but the class is public on both. */
   if([request isKindOfClass:[NSPersistentHistoryChangeRequest class]])
    return [self _executeHistoryRequest:(NSPersistentHistoryChangeRequest *)request error:error];

   if(error!=NULL)
    *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"%@ does not support request type %lu",[self type],(unsigned long)[request requestType]] forKey:NSLocalizedDescriptionKey]];

   return nil;
}

/* ------------------------------------------------------------------ */
#pragma mark - Schema migration
/* ------------------------------------------------------------------ */

/* The framework's automatic migration copies a store through
   NSMigrationManager into a second store and then renames files over the
   first - which a database on the far end of a socket has none of.  So this
   store migrates itself, in place, by reconciling the tables it finds with
   the ones the model asks for.  See the README for the option an
   application passes to ask for it.
 
   What is reconciled: entities and properties added, removed or renamed
   (through renamingIdentifier), and attribute types that PostgreSQL can
   widen without losing anything.  Anything else - a changed inheritance
   chain, a type change that could lose data - is refused by name, and the
   answer for those is a mapping model and NSMigrationManager, which need
   nothing special from this store. */


/* The columns of a table as the database has them: name -> type, plus the
   names of the generated ones. */
-(NSDictionary *)_columnTypesForTable:(NSString *)table generated:(NSMutableSet *)generated {
   id<CDSQLResult> result=[self execute:[self columnsInTableSQL] parameters:[NSArray arrayWithObject:table] error:NULL];

   if(result==nil)
    return nil;

   NSMutableDictionary *columns=[NSMutableDictionary dictionary];
   int                  i,count=(int)[result rowCount];

   for(i=0;i<count;i++){
    NSString *name=[result stringAtRow:i column:0];

    [columns setObject:[result stringAtRow:i column:1] forKey:name];

    if(generated!=nil && [self introspectedColumnIsGenerated:[result stringAtRow:i column:2]])
     [generated addObject:name];
   }

   
   return columns;
}

-(NSArray *)_tableNamesInSchema {
   id<CDSQLResult> result=[self execute:[self tablesInSchemaSQL] parameters:nil error:NULL];

   if(result==nil)
    return [NSArray array];

   NSMutableArray *names=[NSMutableArray array];
   int             i,count=(int)[result rowCount];

   for(i=0;i<count;i++)
    [names addObject:[result stringAtRow:i column:0]];

   
   return names;
}

/* Whether the store was written by a model this one no longer matches.
   The question is asked of the framework, so that a store opened for one
   configuration is judged on that configuration's entities alone - which
   is what the coordinator would have done. */
-(BOOL)_needsMigrationForMetadata:(NSDictionary *)metadata {
   if([metadata objectForKey:NSStoreModelVersionHashesKey]==nil)
    return NO;   /* nothing to compare against */

   return ![[[self persistentStoreCoordinator] managedObjectModel]
               isConfiguration:[self configurationName] compatibleWithStoreMetadata:metadata];
}

-(BOOL)_failMigration:(NSError **)error reason:(NSString *)reason {
   if(error!=NULL)
    *error=[NSError errorWithDomain:NSCocoaErrorDomain
                               code:NSPersistentStoreIncompatibleSchemaError
                           userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"%@  Migrate with a mapping model and NSMigrationManager instead.",reason]
                                                                forKey:NSLocalizedDescriptionKey]];
   return NO;
}

/* Renames first: an entity or property that carries a renamingIdentifier
   naming something the store already has is the same thing under a new
   name, and its data is kept. */
-(BOOL)_applyEntityRenamesAmong:(NSArray *)entities error:(NSError **)error {
   for(NSEntityDescription *entity in entities){
    NSString *oldName=[entity renamingIdentifier];

    if(oldName==nil || [oldName isEqualToString:[entity name]])
     continue;
    if([_entityIDs objectForKey:[entity name]]!=nil)
     continue;   /* already renamed, or never had the old name */

    NSNumber *entityID=[_entityIDs objectForKey:oldName];

    if(entityID==nil)
     continue;   /* a new entity that happens to carry an identifier */

    if(![self _command:@"UPDATE \"Z_PRIMARYKEY\" SET \"Z_NAME\" = $1 WHERE \"Z_NAME\" = $2"
            parameters:[NSArray arrayWithObjects:[entity name],oldName,nil]
                 error:error])
     return NO;

    /* A root entity names its table, so that is renamed too. */
    if([entity superentity]==nil){
     NSString *oldTable=[@"Z" stringByAppendingString:[oldName uppercaseString]];

     if([self tableExists:oldTable] && ![self tableExists:tableNameForEntity(entity)] &&
        ![self _command:[NSString stringWithFormat:@"ALTER TABLE %@ RENAME TO %@",quoted(oldTable),quoted(tableNameForEntity(entity))] parameters:nil error:error])
      return NO;
    }

    [_entityIDs removeObjectForKey:oldName];
    [self _registerEntityID:[entityID longLongValue] forName:[entity name]];
   }

   return YES;
}

/* ------------------------------------------------------------------ */
#pragma mark - Indexes
/* ------------------------------------------------------------------ */

/* The indexes Core Data's SQLite store makes - on a join table's second
   column then its first, on the entity column of a table shared by
   subentities, on each to-one's foreign key, and each fetch index - named
   as it names them, and made where the store lacks them: when the schema
   is created, and when it is brought up to a model.  An index this store
   cannot express (an R-tree, an expression, a to-many) is left out, as is
   a fetch index that is only a to-one, its foreign key's index being it;
   a partial predicate the dialect or the translator cannot take is
   dropped, the index then covering every row. */
-(BOOL)_createIndexesForEntities:(NSArray *)entities error:(NSError **)error {
   NSMutableSet *existing=[NSMutableSet set];
   id<CDSQLResult> result=[self execute:[self indexesInSchemaSQL] parameters:nil error:error];

   if(result==nil)
    return NO;

   NSUInteger row,count=[result rowCount];

   for(row=0;row<count;row++){
    NSString *name=[result stringAtRow:row column:0];

    if(name!=nil)
     [existing addObject:[name lowercaseString]];
   }

   NSMutableArray *statements=[NSMutableArray array];
   NSMutableSet   *joins=[NSMutableSet set];

   for(NSEntityDescription *entity in entities)
    for(NSRelationshipDescription *candidate in [[entity relationshipsByName] allValues]){
     if(!relationshipUsesJoinTable(candidate))
      continue;

     /* The canonical side, whichever side the dictionary gives first:
        the columns, key and index come out the same every time. */
     NSRelationshipDescription *relationship=[self _canonicalJoinRelationship:candidate];
     NSDictionary *join=[self _joinSpecForRelationship:relationship];
     NSString     *table=[join objectForKey:@"table"];

     if([joins containsObject:table])
      continue;
     [joins addObject:table];

     NSString *second=[join objectForKey:@"destinationColumn"];

     [statements addObject:[NSArray arrayWithObjects:[NSString stringWithFormat:@"%@_%@_INDEX",table,second],table,
                               [NSString stringWithFormat:@"%@, %@",quoted(second),quoted([join objectForKey:@"ownerColumn"])],@"",nil]];
    }

   for(NSEntityDescription *entity in entities){
    if([entity superentity]!=nil)
     continue;

    NSString            *table=tableNameForEntity(entity);

    if([[entity subentities] count]>0)
     [statements addObject:[NSArray arrayWithObjects:[NSString stringWithFormat:@"%@_Z_ENT_INDEX",table],table,quoted(@"Z_ENT"),@"",nil]];

    for(NSArray *entry in [columnsOfTable(entity) objectForKey:@"list"]){
     if([[entry objectAtIndex:1] isKindOfClass:[NSRelationshipDescription class]]){
      NSString *column=[entry objectAtIndex:0];

      [statements addObject:[NSArray arrayWithObjects:[NSString stringWithFormat:@"%@_%@_INDEX",table,column],table,quoted(column),@"",nil]];
     }
    }
   }

   for(NSEntityDescription *entity in entities)
    for(NSFetchIndexDescription *index in [entity indexes]){
     NSArray *statement=[self _indexStatementForFetchIndex:index];

     if(statement!=nil)
      [statements addObject:statement];
    }

   NSUInteger limit=[self maximumIdentifierLength];

   for(NSArray *statement in statements){
    NSString *name=[statement objectAtIndex:0];

    if(limit>0 && [name length]>limit)
     name=[name substringToIndex:limit];
    if([existing containsObject:[name lowercaseString]])
     continue;

    NSString *where=[statement objectAtIndex:3];
    NSString *what=([statement count]>4)?[statement objectAtIndex:4]:[NSString stringWithFormat:@"(%@)",[statement objectAtIndex:2]];
    NSString *sql=[NSString stringWithFormat:@"CREATE INDEX %@ ON %@ %@%@",quoted(name),quoted([statement objectAtIndex:1]),
                                             what,[where length]>0?[@" WHERE " stringByAppendingString:where]:@""];

    if(![self _command:sql parameters:nil error:error])
     return NO;
    [existing addObject:[name lowercaseString]];
   }

   return YES;
}

/* The columns of an R-tree fetch index, quoted, in the order of its
   elements; nil for an index that is not one.  Elements are attributes,
   or elements of a composite by their key paths (FreeCoreData's
   extension, the framework's NSFetchIndexElementDescription.h). */
static NSArray *columnsOfRTreeIndex(NSFetchIndexDescription *index){
   NSMutableArray *columns=[NSMutableArray array];

   for(NSFetchIndexElementDescription *element in [index elements]){
    NSPropertyDescription *property=[element property];

    if([element collationType]!=NSFetchIndexElementTypeRTree ||
       ![property isKindOfClass:[NSAttributeDescription class]] || [property isTransient])
     return nil;
    [columns addObject:quoted(columnOf([index entity],[element propertyName]))];
   }
   return ([columns count]>0)?columns:nil;
}

/* name, table, columns, WHERE, and what the index is when it is no B-tree
   of the columns - or nil for an index this store leaves out.

   An R-tree index of two elements, a point's, is kept as the database
   keeps points where the dialect says how (spatialIndexOfColumns:), and
   any other as a B-tree of its columns, whose ranges it serves. */
-(NSArray *)_indexStatementForFetchIndex:(NSFetchIndexDescription *)index {
   NSEntityDescription *entity=[index entity];
   NSArray             *elements=[index elements];
   NSMutableArray      *columns=[NSMutableArray array];
   NSArray             *rtree=columnsOfRTreeIndex(index);

   if([elements count]==0)
    return nil;

   for(NSFetchIndexElementDescription *element in elements){
    NSPropertyDescription *property=[element property];
    NSString              *column;

    if([element collationType]!=NSFetchIndexElementTypeBinary && rtree==nil)
     return nil;
    if([property isKindOfClass:[NSRelationshipDescription class]]){
     if([(NSRelationshipDescription *)property isToMany] || [elements count]==1)
      return nil;
     column=quoted(columnOf([index entity],[property name]));
    }
    else if([property isKindOfClass:[NSAttributeDescription class]] && ![property isTransient]){
     /* An element of a composite by its key path ("location.latitude"),
        whose column is the element's. */
     column=quoted(columnOf([index entity],[element propertyName]));
     if([self respondsToSelector:@selector(indexedColumn:attributeType:)])
      column=[self indexedColumn:column attributeType:[(NSAttributeDescription *)property attributeType]];
    }
    else
     return nil;

    [columns addObject:[NSString stringWithFormat:@"%@ %@",column,[element isAscending]?@"ASC":@"DESC"]];
   }

   NSString *where=@"";

   if([index partialIndexPredicate]!=nil && [self respondsToSelector:@selector(supportsPartialIndexes)] && [self supportsPartialIndexes]){
    NSMutableArray *bindings=[NSMutableArray array];
    NSString       *clause=[self _translatePredicate:[index partialIndexPredicate] entity:entity bindings:bindings];

    /* No alias in an index, and no parameters: each $n becomes its
       value, last first so that $1 does not take $10's place. */
    clause=[clause stringByReplacingOccurrencesOfString:[CDSQLOuterAlias stringByAppendingString:@"."] withString:@""];
    for(NSUInteger n=[bindings count];clause!=nil && n>0;n--){
     id        value=[bindings objectAtIndex:n-1];
     NSString *literal=(value==[NSNull null])?@"NULL"
         :[NSString stringWithFormat:@"'%@'",[[value description] stringByReplacingOccurrencesOfString:@"'" withString:@"''"]];

     clause=[clause stringByReplacingOccurrencesOfString:[NSString stringWithFormat:@"$%lu",(unsigned long)n] withString:literal];
    }
    if(clause!=nil)
     where=clause;
   }

   NSString *name=[NSString stringWithFormat:@"Z_%@_%@",[entity name],[index name]];

   if([rtree count]==2 && [self respondsToSelector:@selector(spatialIndexOfColumns:)])
    return [NSArray arrayWithObjects:name,tableNameForEntity(entity),@"",where,[self spatialIndexOfColumns:rtree],nil];

   return [NSArray arrayWithObjects:name,tableNameForEntity(entity),[columns componentsJoinedByString:@", "],where,nil];
}

/* That the rows a predicate keeps lie within the box it bounds a point's
   spatial index to (see -_indexStatementForFetchIndex:), as a condition on
   the fetched row the index serves: of the entity's (or one it inherits
   from) whose key paths the predicate bounds both - a row without a value
   for one would not be in the box, yet may match a predicate that asks
   nothing of it.  nil when there is none. */
-(NSString *)_spatialConditionForPredicate:(NSPredicate *)predicate entity:(NSEntityDescription *)entity {
   if(predicate==nil || ![self respondsToSelector:@selector(spatialConditionOfColumns:low:high:)])
    return nil;

   NSMutableDictionary *bounds=nil;
   NSEntityDescription *declaring;

   for(declaring=entity;declaring!=nil;declaring=[declaring superentity])
    for(NSFetchIndexDescription *index in [declaring indexes]){
     NSArray *columns=columnsOfRTreeIndex(index);

     if([columns count]!=2)
      continue;
     if(bounds==nil){
      bounds=[NSMutableDictionary dictionary];
      collectBoundsOfPredicate(predicate,bounds);
     }

     double          low[2],high[2];
     NSMutableArray *qualified=[NSMutableArray array];
     NSUInteger      i;

     for(i=0;i<2;i++){
      NSArray *range=[bounds objectForKey:[[[index elements] objectAtIndex:i] propertyName]];

      if(range==nil)
       break;
      low[i]=MAX([[range objectAtIndex:0] doubleValue],-DBL_MAX);
      high[i]=MIN([[range objectAtIndex:1] doubleValue],DBL_MAX);
      [qualified addObject:[NSString stringWithFormat:@"%@.%@",CDSQLOuterAlias,[columns objectAtIndex:i]]];
     }
     if(i==2)
      return [self spatialConditionOfColumns:qualified low:low high:high];
    }

   return nil;
}

/* Reconciles one root entity's table with the columns the model asks for. */
-(BOOL)_migrateTableForRootEntity:(NSEntityDescription *)entity amongEntities:(NSArray *)entities error:(NSError **)error {
   NSString *table=tableNameForEntity(entity);
   NSArray  *specs=[self _columnSpecsForRootEntity:entity amongEntities:entities];

   if(![self tableExists:table]){
    NSMutableArray *columns=[NSMutableArray array];

    for(NSDictionary *spec in specs)
     [columns addObject:[self columnDefinitionFromSpec:spec]];

    return [self _command:[NSString stringWithFormat:@"CREATE TABLE IF NOT EXISTS %@ (%@)",quoted(table),[columns componentsJoinedByString:@", "]]
               parameters:nil
                    error:error];
   }

   NSMutableSet *generated=[NSMutableSet set];
   NSDictionary *actual=[self _columnTypesForTable:table generated:generated];
   NSMutableSet *expected=[NSMutableSet set];

   /* The old column name of a property that was renamed, so that its data
      can be carried across rather than dropped and re-added. */
   NSMutableDictionary *renamedFrom=[NSMutableDictionary dictionary];
   NSMutableDictionary *propertyOfColumn=[NSMutableDictionary dictionary];

   for(NSArray *entry in [columnsOfTable(entity) objectForKey:@"list"]){
    NSPropertyDescription *property=[entry objectAtIndex:1];
    NSString              *oldName=[property renamingIdentifier];

    [propertyOfColumn setObject:property forKey:[entry objectAtIndex:0]];

    if(oldName!=nil && ![oldName isEqualToString:[property name]])
     [renamedFrom setObject:columnNameForProperty(oldName) forKey:[entry objectAtIndex:0]];
   }

   for(NSDictionary *spec in specs){
    NSString *name=[spec objectForKey:@"name"];
    NSString *type=[spec objectForKey:@"type"];
    NSString *generatedFrom=[spec objectForKey:@"generatedFrom"];
    NSString *existingType=[actual objectForKey:name];

    [expected addObject:name];

    if(existingType==nil){
     NSString *oldName=[renamedFrom objectForKey:name];

     if(oldName!=nil && [actual objectForKey:oldName]!=nil){
      if(![self command:[self renameColumnSQLForTable:table from:oldName definition:[self columnDefinitionFromSpec:spec]] parameters:nil error:error])
       return NO;

      /* The renamed column carries on through the checks below: a
         property can be renamed and retyped in the same version. */
      [expected addObject:oldName];   /* consumed by the rename */
      existingType=[actual objectForKey:oldName];
     }
     else {
      if(![self _command:[NSString stringWithFormat:@"ALTER TABLE %@ ADD COLUMN %@",quoted(table),[self columnDefinitionFromSpec:spec]] parameters:nil error:error])
       return NO;

      /* As Apple's lightweight migration does: the rows there already get
         the new attribute's default value. */
      NSPropertyDescription *property=[propertyOfColumn objectForKey:name];
      id                     value=[property isKindOfClass:[NSAttributeDescription class]]?[(NSAttributeDescription *)property defaultValue]:nil;

      if(value!=nil && generatedFrom==nil){
       NSMutableArray *entityIDs=[NSMutableArray array];

       [self _collectEntityIDsOfEntity:declaringEntity([property entity],[property name]) into:entityIDs];
       if([entityIDs count]>0){
        NSMutableArray *bindings=[NSMutableArray array];
        NSString       *placeholder=placeholderForBinding(bindings,property,value);

        if(![self _command:[NSString stringWithFormat:@"UPDATE %@ SET %@ = %@ WHERE \"Z_ENT\" IN (%@)",quoted(table),quoted(name),placeholder,[entityIDs componentsJoinedByString:@", "]]
                parameters:bindings error:error])
         return NO;
       }
      }
      continue;
     }
    }

    /* A column that became generated (or stopped being one) is rebuilt:
       its values are derived, so nothing is lost. */
    if((generatedFrom!=nil)!=[generated containsObject:name]){
     if(![self _command:[NSString stringWithFormat:@"ALTER TABLE %@ DROP COLUMN %@",quoted(table),quoted(name)] parameters:nil error:error] ||
        ![self _command:[NSString stringWithFormat:@"ALTER TABLE %@ ADD COLUMN %@",quoted(table),[self columnDefinitionFromSpec:spec]] parameters:nil error:error])
      return NO;
     continue;
    }

    /* Both sides in the database's own spelling: the DDL type may carry a
       length or a collation that information_schema does not report. */
    if([existingType isEqualToString:[self introspectedTypeForColumnType:type]])
     continue;

    /* A Transformable column becoming an array of values, or ceasing to
       be one, is not a change of type the database can make: its values
       are rewritten, by -_convertArrayColumnsWithError:, after this. */
    NSPropertyDescription *columnProperty=[propertyOfColumn objectForKey:name];
    NSString              *arrayType=[self introspectedTypeForColumnType:[self arrayColumnType]];

    if([columnProperty isKindOfClass:[NSAttributeDescription class]] &&
       [(NSAttributeDescription *)columnProperty attributeType]==NSTransformableAttributeType &&
       ([existingType isEqualToString:arrayType] || [[self introspectedTypeForColumnType:type] isEqualToString:arrayType]))
     continue;

    if(![self columnTypeChangeIsSafeFrom:existingType to:[self introspectedTypeForColumnType:type]])
     return [self _failMigration:error
                          reason:[NSString stringWithFormat:@"%@.%@ would change from %@ to %@, which could lose data.",[entity name],name,existingType,[self introspectedTypeForColumnType:type]]];

    if(![self command:[self changeColumnTypeSQLForTable:table column:name definition:[self columnDefinitionFromSpec:spec]] parameters:nil error:error])
     return NO;
   }

   /* Columns the model no longer has. */
   for(NSString *name in actual)
    if(![expected containsObject:name] &&
       ![self _command:[NSString stringWithFormat:@"ALTER TABLE %@ DROP COLUMN %@",quoted(table),quoted(name)] parameters:nil error:error])
     return NO;

   return YES;
}

/* A store made before columns were named as Apple's store names them kept
   siblings' properties of one name in one column, Z<NAME>, and an ordered
   to-many's order in Z_FOK_<to-many>.  Each column it lacks is added, with
   the values of its own entities' rows moved into it from the column they
   shared - those of the property's declaring entity and its subentities,
   by Z_ENT - and the foreign keys' indexes made.  A store that has its
   columns already, made since or upgraded before, is left as it is.  This
   comes before any schema migration, which would otherwise add the column
   empty and drop the order column. */
/* A shared column's value for the column of spec: it was typed after the
   first sibling to declare it, which may not be this one's type. */
-(NSString *)_legacyValue:(NSString *)column forSpec:(NSDictionary *)spec {
   if(![self respondsToSelector:@selector(expression:castToColumnType:)])
    return column;
   return [self expression:column castToColumnType:[spec objectForKey:@"type"]];
}

-(BOOL)_upgradeColumnNamesOfStoreWithMetadata:(NSDictionary *)metadata error:(NSError **)error {
   NSArray *entities=[self _storeEntities];
   BOOL     upgraded=NO;

   for(NSEntityDescription *entity in entities){
    if([entity superentity]!=nil)
     continue;

    NSString *table=tableNameForEntity(entity);

    if(![self tableExists:table])
     continue;

    NSDictionary        *existing=[self _columnTypesForTable:table generated:nil];
    NSMutableDictionary *specs=[NSMutableDictionary dictionary];

    for(NSDictionary *spec in [self _columnSpecsForRootEntity:entity amongEntities:entities])
     [specs setObject:spec forKey:[spec objectForKey:@"name"]];

    for(NSArray *entry in [columnsOfTable(entity) objectForKey:@"list"]){
     NSString              *column=[entry objectAtIndex:0];
     NSPropertyDescription *property=[entry objectAtIndex:1];
     NSString              *legacy=columnNameForProperty([property name]);
     NSDictionary          *spec=[specs objectForKey:column];

     if([entry count]>2)
      continue;   /* a composite's element: never named otherwise */
     if([existing objectForKey:column]!=nil || [existing objectForKey:legacy]==nil ||
        spec==nil || [spec objectForKey:@"generatedFrom"]!=nil)
      continue;

     NSMutableArray *entityIDs=[NSMutableArray array];

     [self _collectEntityIDsOfEntity:declaringEntity([property entity],[property name]) into:entityIDs];
     if(![self _command:[NSString stringWithFormat:@"ALTER TABLE %@ ADD COLUMN %@",quoted(table),[self columnDefinitionFromSpec:spec]] parameters:nil error:error] ||
        ![self _command:[NSString stringWithFormat:@"UPDATE %@ SET %@ = %@, %@ = NULL WHERE \"Z_ENT\" IN (%@)",quoted(table),quoted(column),[self _legacyValue:quoted(legacy) forSpec:spec],quoted(legacy),[entityIDs componentsJoinedByString:@", "]] parameters:nil error:error])
      return NO;
     upgraded=YES;
    }

    for(NSEntityDescription *other in entities)
     for(NSRelationshipDescription *incoming in [[other relationshipsByName] allValues]){
      if(![incoming isToMany] || ![incoming isOrdered] || relationshipUsesJoinTable(incoming) ||
         rootEntity([incoming destinationEntity])!=entity)
       continue;

      NSString     *column=foreignKeyOrderColumn(incoming);
      NSString     *legacy=legacyForeignKeyOrderColumn(incoming);
      NSDictionary *spec=[specs objectForKey:column];

      if([existing objectForKey:column]!=nil || [existing objectForKey:legacy]==nil || spec==nil)
       continue;

      NSMutableArray *entityIDs=[NSMutableArray array];

      [self _collectEntityIDsOfEntity:[incoming destinationEntity] into:entityIDs];
      if(![self _command:[NSString stringWithFormat:@"ALTER TABLE %@ ADD COLUMN %@",quoted(table),[self columnDefinitionFromSpec:spec]] parameters:nil error:error] ||
         ![self _command:[NSString stringWithFormat:@"UPDATE %@ SET %@ = %@ WHERE \"Z_ENT\" IN (%@)",quoted(table),quoted(column),quoted(legacy),[entityIDs componentsJoinedByString:@", "]] parameters:nil error:error])
       return NO;
      upgraded=YES;
     }
   }

   /* A store to be migrated after this is left to the migration, which
      makes its indexes at its end, for the model it migrates to: an entity
      new in that model has no Z_ENT yet here, nor its table, its join
      tables or its new columns.  Any other store the model matches is
      given the indexes it lacks, whether or not this open upgraded it: on
      MySQL the columns an earlier open added stay when that open fails
      after, since DDL commits there, and no later open would upgrade
      them, nor index them, again.  A store with no version hashes is
      indexed only when upgraded, as before: nothing says the model
      matches it.  The metadata is the one read from the store: on macOS
      [self metadata] does not give back the version hashes just set, and
      the store would never be found to need migrating here. */
   if([self _needsMigrationForMetadata:metadata])
    return YES;
   if(!upgraded && [metadata objectForKey:NSStoreModelVersionHashesKey]==nil)
    return YES;
   return [self _createIndexesForEntities:entities error:error];
}

/* The one value sql answers, as a string: nil if it answers NULL or no
   row, and *failed set if it fails. */
-(NSString *)_valueOfQuery:(NSString *)sql parameters:(NSArray *)parameters failed:(BOOL *)failed error:(NSError **)error {
   id<CDSQLResult> result=[self execute:sql parameters:parameters error:error];

   if(result==nil){
    *failed=YES;
    return nil;
   }
   if([result rowCount]==0 || [result isNullAtRow:0 column:0])
    return nil;
   return [result stringAtRow:0 column:0];
}

/* Every key that names a row of entity's subtree, renumbered by offset as
   the rows were: the foreign keys of the to-ones to it, the join rows of
   the many-to-manys on either side of it, and the history of its changes.
   A column is moved once, however many entities inherit its relationship. */
-(BOOL)_renumberReferencesToEntity:(NSEntityDescription *)entity by:(long long)offset among:(NSArray *)entities error:(NSError **)error {
   NSMutableSet        *columns=[NSMutableSet set];
   NSMutableDictionary *tableColumns=[NSMutableDictionary dictionary];

   for(NSEntityDescription *each in entities)
    for(NSRelationshipDescription *relationship in [[each relationshipsByName] allValues]){
     NSMutableArray *references=[NSMutableArray array];   /* [table, column] */

     if(relationshipUsesJoinTable(relationship)){
      NSRelationshipDescription *canonical=[self _canonicalJoinRelationship:relationship];
      NSDictionary              *join=[self _joinSpecForRelationship:canonical];

      if(entityIsKindOfEntity([canonical entity],entity))
       [references addObject:[NSArray arrayWithObjects:[join objectForKey:@"table"],[join objectForKey:@"ownerColumn"],nil]];
      if(entityIsKindOfEntity([canonical destinationEntity],entity))
       [references addObject:[NSArray arrayWithObjects:[join objectForKey:@"table"],[join objectForKey:@"destinationColumn"],nil]];
     }
     else if(![relationship isToMany] && entityIsKindOfEntity([relationship destinationEntity],entity))
      [references addObject:[NSArray arrayWithObjects:tableNameForEntity([relationship entity]),columnOfProperty(relationship),nil]];

     for(NSArray *reference in references){
      NSString *table=[reference objectAtIndex:0];
      NSString *column=[reference objectAtIndex:1];

      if([columns containsObject:reference])
       continue;
      [columns addObject:reference];

      NSDictionary *existing=[tableColumns objectForKey:table];

      if(existing==nil){
       existing=[self tableExists:table]?[self _columnTypesForTable:table generated:[NSMutableSet set]]:[NSDictionary dictionary];
       [tableColumns setObject:existing forKey:table];
      }
      if([existing objectForKey:column]==nil)
       continue;

      if(![self _command:[NSString stringWithFormat:@"UPDATE %@ SET %@ = %@ + %lld WHERE %@ IS NOT NULL",quoted(table),quoted(column),quoted(column),offset,quoted(column)]
              parameters:nil error:error])
       return NO;
     }
    }

   if([self tableExists:@"Z_ACHANGE"]){
    NSMutableArray *names=[NSMutableArray array];
    NSMutableArray *placeholders=[NSMutableArray array];

    for(NSEntityDescription *each in entities)
     if(entityIsKindOfEntity(each,entity)){
      [names addObject:[each name]];
      [placeholders addObject:[NSString stringWithFormat:@"$%lu",(unsigned long)[names count]]];
     }

    if(![self _command:[NSString stringWithFormat:@"UPDATE \"Z_ACHANGE\" SET \"ZENTITYPK\" = \"ZENTITYPK\" + %lld WHERE \"ZENTITY\" IN (%@)",offset,[placeholders componentsJoinedByString:@", "]]
            parameters:names error:error])
     return NO;
   }

   return YES;
}

/* Whether the keys naming entity's rows can follow them when they are
   renumbered.  Not where a relationship now points above it - at a new
   parent, say, where before it pointed at entity: its column holds keys
   of entity's rows and of the parent's own alike, and the store keeps
   only the hashes of the model it was made with, not which one each key
   was.  Such a column with keys in it refuses the migration, naming the
   relationship: a mapping model has to say what it meant. */
-(BOOL)_canRenumberReferencesToEntity:(NSEntityDescription *)entity among:(NSArray *)entities error:(NSError **)error {
   for(NSEntityDescription *each in entities)
    for(NSRelationshipDescription *relationship in [[each relationshipsByName] allValues]){
     NSMutableArray *references=[NSMutableArray array];   /* [table, column] */

     if(relationshipUsesJoinTable(relationship)){
      NSRelationshipDescription *canonical=[self _canonicalJoinRelationship:relationship];
      NSDictionary              *join=[self _joinSpecForRelationship:canonical];

      if(entityIsKindOfEntity(entity,[canonical entity]) && !entityIsKindOfEntity([canonical entity],entity))
       [references addObject:[NSArray arrayWithObjects:[join objectForKey:@"table"],[join objectForKey:@"ownerColumn"],nil]];
      if(entityIsKindOfEntity(entity,[canonical destinationEntity]) && !entityIsKindOfEntity([canonical destinationEntity],entity))
       [references addObject:[NSArray arrayWithObjects:[join objectForKey:@"table"],[join objectForKey:@"destinationColumn"],nil]];
     }
     else if(![relationship isToMany] && entityIsKindOfEntity(entity,[relationship destinationEntity]) &&
             !entityIsKindOfEntity([relationship destinationEntity],entity))
      [references addObject:[NSArray arrayWithObjects:tableNameForEntity([relationship entity]),columnOfProperty(relationship),nil]];

     for(NSArray *reference in references){
      NSString *table=[reference objectAtIndex:0];
      NSString *column=[reference objectAtIndex:1];

      if(![self tableExists:table] || [[self _columnTypesForTable:table generated:[NSMutableSet set]] objectForKey:column]==nil)
       continue;

      id<CDSQLResult> used=[self execute:[NSString stringWithFormat:@"SELECT 1 FROM %@ WHERE %@ IS NOT NULL LIMIT 1",quoted(table),quoted(column)] parameters:nil error:error];

      if(used==nil)
       return NO;
      if([used rowCount]==0)
       continue;

      if(error!=NULL){
       NSString *named=[NSString stringWithFormat:@"%@.%@",[[relationship entity] name],[relationship name]];
       NSString *reason=[NSString stringWithFormat:@"%@ is put under %@, and its rows are renumbered past the keys %@ has: %@, which points at %@, holds keys of both, and which each one is cannot be told.  Migrate the store with a mapping model.",
                                                   [entity name],[[entity superentity] name],[rootEntity(entity) name],named,[[relationship destinationEntity] name]];

       *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSMigrationMissingMappingModelError
                              userInfo:[NSDictionary dictionaryWithObject:reason forKey:NSLocalizedDescriptionKey]];
      }
      return NO;
     }
    }

   return YES;
}

/* An entity that was a root and is now another's subentity - a parent
   added above it - kept its rows in a table of its own, named after it:
   they go into its new root's table (made, or brought up to the model,
   just before), with their entity numbers as they were, and its own table
   goes.  They keep their keys, and so their objects' IDs, unless the
   root's table has keys of its own as high (the parent had rows already,
   or another former root went in first): then they are renumbered past
   them, and every key naming them with them - unless a key that may name
   them is kept where it cannot be told from a key of another row
   (-_canRenumberReferencesToEntity:...), and the migration is refused
   before anything is written.  Its bookkeeping row names
   its super now, and the root's key space starts past every key it took
   in, which a new object of the hierarchy draws from.  The tables taken
   in are dropped last, after the bookkeeping: a server that commits at a
   DROP (MySQL) has then nothing left undone. */
-(BOOL)_moveRerootedEntitiesAmong:(NSArray *)entities error:(NSError **)error {
   NSMutableArray      *moves=[NSMutableArray array];       /* [entity, own table, offset] */
   NSMutableDictionary *tops=[NSMutableDictionary dictionary];   /* root name -> highest key */
   NSMutableArray      *taken=[NSMutableArray array];
   NSMutableArray      *roots=[NSMutableArray array];
   NSMutableArray      *renumbered=[NSMutableArray array];   /* [entity, offset] */
   BOOL                 failed=NO;

   /* What moves, and by how much, worked out before anything is written:
      a move may yet be refused. */
   for(NSEntityDescription *entity in entities){
    NSEntityDescription *root=rootEntity(entity);
    NSString            *own=[@"Z" stringByAppendingString:[[entity name] uppercaseString]];
    NSString            *table=tableNameForEntity(entity);

    if(root==entity || [own isEqualToString:table] || ![self tableExists:own])
     continue;

    NSString *lowest=[self _valueOfQuery:[NSString stringWithFormat:@"SELECT MIN(\"Z_PK\") FROM %@",quoted(own)] parameters:nil failed:&failed error:error];
    NSString *ownTop=[self _valueOfQuery:[NSString stringWithFormat:@"SELECT MAX(\"Z_PK\") FROM %@",quoted(own)] parameters:nil failed:&failed error:error];
    NSNumber *top=[tops objectForKey:[root name]];

    if(top==nil){
     NSString *rootID=[NSString stringWithFormat:@"%lld",[self _entityIDForEntity:root]];
     NSString *highest=[self _valueOfQuery:[NSString stringWithFormat:@"SELECT MAX(\"Z_PK\") FROM %@",quoted(table)] parameters:nil failed:&failed error:error];
     NSString *handedOut=[self _valueOfQuery:@"SELECT \"Z_MAX\" FROM \"Z_PRIMARYKEY\" WHERE \"Z_ENT\" = $1" parameters:[NSArray arrayWithObject:rootID] failed:&failed error:error];

     top=[NSNumber numberWithLongLong:MAX([highest longLongValue],[handedOut longLongValue])];
    }
    if(failed)
     return NO;

    long long offset=(lowest!=nil && [lowest longLongValue]<=[top longLongValue])?[top longLongValue]:0;

    if(ownTop!=nil)
     top=[NSNumber numberWithLongLong:MAX([top longLongValue],[ownTop longLongValue]+offset)];
    [tops setObject:top forKey:[root name]];
    [moves addObject:[NSArray arrayWithObjects:entity,own,[NSNumber numberWithLongLong:offset],nil]];
   }

   for(NSArray *move in moves)
    if([[move objectAtIndex:2] longLongValue]!=0 &&
       ![self _canRenumberReferencesToEntity:[move objectAtIndex:0] among:entities error:error])
     return NO;

   for(NSArray *move in moves){
    NSEntityDescription *entity=[move objectAtIndex:0];
    NSEntityDescription *root=rootEntity(entity);
    NSString            *own=[move objectAtIndex:1];
    NSString            *table=tableNameForEntity(entity);
    long long            offset=[[move objectAtIndex:2] longLongValue];

    NSDictionary   *from=[self _columnTypesForTable:own generated:[NSMutableSet set]];
    NSDictionary   *to=[self _columnTypesForTable:table generated:[NSMutableSet set]];
    NSMutableArray *columns=[NSMutableArray array];
    NSMutableArray *values=[NSMutableArray array];

    for(NSString *column in [[from allKeys] sortedArrayUsingSelector:@selector(compare:)])
     if([to objectForKey:column]!=nil){
      [columns addObject:quoted(column)];
      if(offset!=0 && [column isEqualToString:@"Z_PK"])
       [values addObject:[NSString stringWithFormat:@"\"Z_PK\" + %lld",offset]];
      else
       [values addObject:quoted(column)];
     }

    if(![self _command:[NSString stringWithFormat:@"INSERT INTO %@ (%@) SELECT %@ FROM %@",quoted(table),[columns componentsJoinedByString:@", "],[values componentsJoinedByString:@", "],quoted(own)] parameters:nil error:error])
     return NO;

    NSString *superID=[NSString stringWithFormat:@"%lld",[self _entityIDForEntity:[entity superentity]]];

    if(![self _command:@"UPDATE \"Z_PRIMARYKEY\" SET \"Z_SUPER\" = $1 WHERE \"Z_NAME\" = $2"
            parameters:[NSArray arrayWithObjects:superID,[entity name],nil] error:error])
     return NO;

    if(offset!=0)
     [renumbered addObject:[NSArray arrayWithObjects:entity,[NSNumber numberWithLongLong:offset],nil]];
    [taken addObject:own];
    if(![roots containsObject:root])
     [roots addObject:root];
   }

   /* Once every row is in its root's table, where the keys naming them
      are now too. */
   for(NSArray *each in renumbered)
    if(![self _renumberReferencesToEntity:[each objectAtIndex:0] by:[[each objectAtIndex:1] longLongValue] among:entities error:error])
     return NO;

   for(NSEntityDescription *root in roots){
    NSString *rootID=[NSString stringWithFormat:@"%lld",[self _entityIDForEntity:root]];
    NSString *top=[self _valueOfQuery:[NSString stringWithFormat:@"SELECT MAX(\"Z_PK\") FROM %@",quoted(tableNameForEntity(root))] parameters:nil failed:&failed error:error];

    if(failed)
     return NO;
    if(top!=nil &&
       ![self _command:[NSString stringWithFormat:@"UPDATE \"Z_PRIMARYKEY\" SET \"Z_MAX\" = %lld WHERE \"Z_ENT\" = $1 AND \"Z_MAX\" < %lld",[top longLongValue],[top longLongValue]]
            parameters:[NSArray arrayWithObject:rootID] error:error])
     return NO;
   }

   for(NSString *own in taken)
    if(![self _command:[self dropTableSQLForTable:own] parameters:nil error:error])
     return NO;

   if([taken count]>0)
    [_entityIDLists removeAllObjects];

   return YES;
}

-(BOOL)_migrateSchemaWithError:(NSError **)error {
   NSArray             *entities=[self _storeEntities];
   NSMutableDictionary *entitiesByName=[NSMutableDictionary dictionary];
   NSMutableArray      *sortedEntities=[NSMutableArray array];

   for(NSEntityDescription *entity in entities)
    [entitiesByName setObject:entity forKey:[entity name]];
   for(NSString *name in [[entitiesByName allKeys] sortedArrayUsingSelector:@selector(compare:)])
    [sortedEntities addObject:[entitiesByName objectForKey:name]];

   if(![self _applyEntityRenamesAmong:sortedEntities error:error])
    return NO;

   /* An entity the store has never seen gets the next free Z_ENT: the
      existing ones keep theirs, because every row records the one it was
      written with. */
   long long nextID=0;

   for(NSNumber *entityID in [_entityIDs allValues])
    nextID=MAX(nextID,[entityID longLongValue]);

   for(NSEntityDescription *entity in sortedEntities){
    if([_entityIDs objectForKey:[entity name]]!=nil)
     continue;

    NSEntityDescription *superentity=[entity superentity];
    long long            superID=(superentity!=nil)?[self _entityIDForEntity:superentity]:0;

    nextID++;

    if(![self _command:@"INSERT INTO \"Z_PRIMARYKEY\" (\"Z_ENT\", \"Z_NAME\", \"Z_SUPER\", \"Z_MAX\") VALUES ($1, $2, $3, 0)"
            parameters:[NSArray arrayWithObjects:
                           [NSString stringWithFormat:@"%lld",nextID],
                           [entity name],
                           [NSString stringWithFormat:@"%lld",superID],
                           nil]
                 error:error])
     return NO;

    [self _registerEntityID:nextID forName:[entity name]];
   }

   /* Entities that are gone from the MODEL - not merely from this store's
      configuration, whose tables belong to someone else and must be left
      alone.  Their bookkeeping row goes, and their table too when no
      entity is left using it. */
   NSDictionary *modelEntities=[[[self persistentStoreCoordinator] managedObjectModel] entitiesByName];
   NSMutableSet *liveTables=[NSMutableSet set];

   for(NSEntityDescription *entity in [modelEntities allValues])
    [liveTables addObject:tableNameForEntity(entity)];

   for(NSString *name in [[_entityIDs allKeys] copy]){
    if([modelEntities objectForKey:name]!=nil)
     continue;

    NSString *table=[@"Z" stringByAppendingString:[name uppercaseString]];

    if(![self _command:@"DELETE FROM \"Z_PRIMARYKEY\" WHERE \"Z_NAME\" = $1" parameters:[NSArray arrayWithObject:name] error:error])
     return NO;

    if(![liveTables containsObject:table] && [self tableExists:table] &&
       ![self _command:[self dropTableSQLForTable:table] parameters:nil error:error])
     return NO;

    [_entityNamesByID removeObjectForKey:[_entityIDs objectForKey:name]];
    [_entityIDs removeObjectForKey:name];
    [_entityIDLists removeAllObjects];
   }

   for(NSEntityDescription *entity in sortedEntities)
    if([entity superentity]==nil && ![self _migrateTableForRootEntity:entity amongEntities:sortedEntities error:error])
     return NO;

   if(![self _moveRerootedEntitiesAmong:sortedEntities error:error])
    return NO;

   /* Join tables: create the ones this configuration asks for, and keep
      every one the whole model still wants - a table belonging to another
      configuration is not ours to drop. */
   NSMutableSet *expectedJoins=[NSMutableSet set];

   for(NSEntityDescription *entity in [modelEntities allValues])
    for(NSRelationshipDescription *relationship in [[entity relationshipsByName] allValues])
     if(relationshipUsesJoinTable(relationship))
      [expectedJoins addObject:[[self _joinSpecForRelationship:relationship] objectForKey:@"table"]];

   for(NSEntityDescription *entity in sortedEntities)
    for(NSRelationshipDescription *candidate in [[entity relationshipsByName] allValues]){
     if(!relationshipUsesJoinTable(candidate))
      continue;

     /* The canonical side, whichever side the dictionary gives first:
        the columns, key and index come out the same every time. */
     NSRelationshipDescription *relationship=[self _canonicalJoinRelationship:candidate];
     NSDictionary *join=[self _joinSpecForRelationship:relationship];
     NSString     *table=[join objectForKey:@"table"];

     [expectedJoins addObject:table];

     if([self tableExists:table])
      continue;

     NSMutableString *columns=[NSMutableString stringWithFormat:@"%@ %@, %@ %@",
                                                                quoted([join objectForKey:@"ownerColumn"]),[self _bigIntegerType],
                                                                quoted([join objectForKey:@"destinationColumn"]),[self _bigIntegerType]];

     if([relationship isOrdered])
      [columns appendFormat:@", %@ %@",quoted(orderColumnForRelationship(relationship)),[self _bigIntegerType]];
     if([[relationship inverseRelationship] isOrdered])
      [columns appendFormat:@", %@ %@",quoted(memberOrderColumnForRelationship(relationship)),[self _bigIntegerType]];

     if(![self _command:[NSString stringWithFormat:@"CREATE TABLE IF NOT EXISTS %@ (%@, PRIMARY KEY (%@, %@))",
                                                   quoted(table),columns,
                                                   quoted([join objectForKey:@"ownerColumn"]),
                                                   quoted([join objectForKey:@"destinationColumn"])]
                parameters:nil error:error])
      return NO;
    }

   for(NSString *table in [self _tableNamesInSchema]){
    if(![table hasPrefix:@"Z_"] || [expectedJoins containsObject:table])
     continue;
    if([table isEqualToString:@"Z_METADATA"] || [table isEqualToString:@"Z_PRIMARYKEY"] ||
       [table isEqualToString:@"Z_ATRANSACTION"] || [table isEqualToString:@"Z_ACHANGE"])
     continue;

    if(![self _command:[self dropTableSQLForTable:table] parameters:nil error:error])
     return NO;
   }

   /* Its indexes too: the ones this model wants and the store lacks. */
   if(![self _createIndexesForEntities:sortedEntities error:error])
    return NO;

   /* The store now matches the model, and says so. */
   NSManagedObjectModel *model=[[self persistentStoreCoordinator] managedObjectModel];
   NSMutableDictionary  *versionHashes=[NSMutableDictionary dictionary];
   NSMutableDictionary  *metadata=[NSMutableDictionary dictionaryWithDictionary:[self metadata]];

   for(NSEntityDescription *entity in entities)
    [versionHashes setObject:[entity versionHash] forKey:[entity name]];

   [metadata setObject:versionHashes forKey:NSStoreModelVersionHashesKey];
   [metadata setObject:[[model versionIdentifiers] allObjects] forKey:NSStoreModelVersionIdentifiersKey];
   [super setMetadata:metadata];

   return [self _writeMetadata:metadata error:error];
}

/* ------------------------------------------------------------------ */
#pragma mark - Persistent history
/* ------------------------------------------------------------------ */

/* The same two tables Apple's SQLite store keeps (and the one here does):
   one row per save, and one row per object changed by it. */
-(BOOL)_prepareHistoryTracking:(NSError **)error {
   if(!_historyTracking)
    return YES;

   if(![self tableExists:@"Z_ATRANSACTION"] &&
      ![self command:[NSString stringWithFormat:@"CREATE TABLE IF NOT EXISTS \"Z_ATRANSACTION\" (\"Z_PK\" %@ PRIMARY KEY, \"ZTIMESTAMP\" %@, \"ZAUTHOR\" %@, \"ZCONTEXTNAME\" %@, \"ZPROCESSID\" %@, \"ZBUNDLEID\" %@)",[self autoIncrementingPrimaryKeyType],[self _doubleType],[self _textType],[self _textType],[self _textType],[self _textType]] parameters:nil error:error])
    return NO;

   if(![self tableExists:@"Z_ACHANGE"] &&
      ![self command:[NSString stringWithFormat:@"CREATE TABLE IF NOT EXISTS \"Z_ACHANGE\" (\"Z_PK\" %@ PRIMARY KEY, \"ZTRANSACTIONID\" %@, \"ZCHANGETYPE\" %@, \"ZENTITY\" %@, \"ZENTITYPK\" %@, \"ZUPDATEDPROPERTIES\" %@, \"ZTOMBSTONE\" %@)",[self autoIncrementingPrimaryKeyType],[self _bigIntegerType],[self _integerType],[self _textType],[self _bigIntegerType],[self _textType],[self _blobType]] parameters:nil error:error])
    return NO;

   return YES;
}

/* The coordinator finds a store's history position through these two, by
   respondsToSelector:, which is how this addon joins in without the
   framework knowing anything about it. */
-(BOOL)_historyTrackingEnabled {
   return _historyTracking;
}

-(long long)_lastHistoryTransactionNumber {
   if(!_historyTracking || ![self tableExists:@"Z_ATRANSACTION"])
    return 0;

   id<CDSQLResult> result=[self execute:@"SELECT COALESCE(MAX(\"Z_PK\"), 0) FROM \"Z_ATRANSACTION\"" parameters:nil error:NULL];

   if(result==nil)
    return 0;

   long long number=((int)[result rowCount]>0 && ![result isNullAtRow:0 column:0])?[result longLongAtRow:0 column:0]:0;

   
   return number;
}

/* Opens a transaction row inside the caller's BEGIN/COMMIT and answers its
   number (0 on failure).  RETURNING gives the number back in the same
   statement. */
-(long long)_recordHistoryTransactionWithContext:(NSManagedObjectContext *)context error:(NSError **)error {
   NSString *author=[context transactionAuthor];
   NSString *contextName=[context name];
   NSString *processID=[NSString stringWithFormat:@"%d",(int)[[NSProcessInfo processInfo] processIdentifier]];
   NSString *bundleID=[[NSBundle mainBundle] bundleIdentifier];

   if(bundleID==nil)
    bundleID=[[NSProcessInfo processInfo] processName];

   NSArray *parameters=[NSArray arrayWithObjects:
                           [NSString stringWithFormat:@"%.17g",[[NSDate date] timeIntervalSinceReferenceDate]],
                           (author!=nil)?(id)author:(id)[NSNull null],
                           (contextName!=nil)?(id)contextName:(id)[NSNull null],
                           processID,
                           (bundleID!=nil)?(id)bundleID:(id)[NSNull null],
                           nil];

   return [self insertHistoryTransactionWithParameters:parameters error:error];
}

-(BOOL)_recordHistoryChangeInTransaction:(long long)transactionID
                                    type:(int)changeType
                                  entity:(NSEntityDescription *)entity
                              primaryKey:(long long)primaryKey
                       updatedProperties:(NSString *)updatedProperties
                               tombstone:(NSData *)tombstone
                                   error:(NSError **)error {
   NSArray *parameters=[NSArray arrayWithObjects:
                           [NSString stringWithFormat:@"%lld",transactionID],
                           [NSString stringWithFormat:@"%d",changeType],
                           [entity name],
                           [NSString stringWithFormat:@"%lld",primaryKey],
                           (updatedProperties!=nil)?(id)updatedProperties:(id)[NSNull null],
                           (tombstone!=nil)?parameterFromData(tombstone):(id)[NSNull null],
                           nil];

   return [self command:@"INSERT INTO \"Z_ACHANGE\" (\"ZTRANSACTIONID\", \"ZCHANGETYPE\", \"ZENTITY\", \"ZENTITYPK\", \"ZUPDATEDPROPERTIES\", \"ZTOMBSTONE\")"
       @" VALUES ($1, $2, $3, $4, $5, $6)" parameters:parameters error:error];
}

/* The tombstone for a deletion: the last values of the entity's attributes
   marked preservesValueInHistoryOnDeletion, keyed by attribute name, as
   +[NSPersistentHistoryChange tombstoneDataWithValues:] keeps them; nil
   when the entity flags none. */
-(NSData *)_tombstoneForEntity:(NSEntityDescription *)entity values:(NSDictionary *)values {
   NSMutableDictionary *preserved=[NSMutableDictionary dictionary];

   for(NSAttributeDescription *attribute in [[entity attributesByName] allValues]){
    if(![attribute preservesValueInHistoryOnDeletion])
     continue;

    id value=[values objectForKey:[attribute name]];

    if(value!=nil && value!=[NSNull null])
     [preserved setObject:value forKey:[attribute name]];
   }

   if([preserved count]==0)
    return nil;

   return [NSPersistentHistoryChange tombstoneDataWithValues:preserved];
}

-(void)_postRemoteChangeNotificationIfEnabled {
   if(!_postsRemoteChangeNotification)
    return;

   NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];

   if(_historyTracking && historySupportedByFramework()){
    NSDictionary *positions=[NSDictionary dictionaryWithObject:[NSNumber numberWithLongLong:[self _lastHistoryTransactionNumber]] forKey:[self identifier]];

    [userInfo setObject:[NSPersistentHistoryToken tokenWithTransactionNumbersByStoreIdentifier:positions] forKey:NSPersistentHistoryTokenKey];
   }
   if([self URL]!=nil)
    [userInfo setObject:[self URL] forKey:@"NSPersistentStoreURL"];

   [[NSNotificationCenter defaultCenter] postNotificationName:NSPersistentStoreRemoteChangeNotification object:[self persistentStoreCoordinator] userInfo:userInfo];
}

/* Records one transaction covering changes already written inside the
   caller's BEGIN/COMMIT.  Deletions hand in their tombstones, which have to
   be read before the rows go. */
-(BOOL)_recordHistoryForInserted:(id)inserted
                         updated:(id)updated
                         deleted:(id)deleted
                       tombstones:(NSDictionary *)tombstones
                         context:(NSManagedObjectContext *)context
                           error:(NSError **)error {
   if(!_historyTracking)
    return YES;

   NSUInteger changeCount=[inserted count]+[updated count]+[deleted count];

   if(changeCount==0)
    return YES;

   long long transactionID=[self _recordHistoryTransactionWithContext:context error:error];

   if(transactionID==0)
    return NO;

   for(NSManagedObject *object in inserted)
    if(![self _recordHistoryChangeInTransaction:transactionID
                                           type:NSPersistentHistoryChangeTypeInsert
                                         entity:[object entity]
                                     primaryKey:primaryKeyFromReferenceObject([self referenceObjectForObjectID:[object objectID]])
                              updatedProperties:nil
                                      tombstone:nil
                                          error:error])
     return NO;

   for(NSManagedObject *object in updated){
    NSArray  *changedKeys=[[[object changedValues] allKeys] sortedArrayUsingSelector:@selector(compare:)];
    NSString *updatedProperties=([changedKeys count]>0)?[changedKeys componentsJoinedByString:@","]:nil;

    if(![self _recordHistoryChangeInTransaction:transactionID
                                           type:NSPersistentHistoryChangeTypeUpdate
                                         entity:[object entity]
                                     primaryKey:primaryKeyFromReferenceObject([self referenceObjectForObjectID:[object objectID]])
                              updatedProperties:updatedProperties
                                      tombstone:nil
                                          error:error])
     return NO;
   }

   for(NSManagedObject *object in deleted)
    if(![self _recordHistoryChangeInTransaction:transactionID
                                           type:NSPersistentHistoryChangeTypeDelete
                                         entity:[object entity]
                                     primaryKey:primaryKeyFromReferenceObject([self referenceObjectForObjectID:[object objectID]])
                              updatedProperties:nil
                                      tombstone:[tombstones objectForKey:[object objectID]]
                                          error:error])
     return NO;

   return YES;
}

/* Records a transaction for a batch operation, which has object IDs rather
   than managed objects in hand. */
-(BOOL)_recordHistoryForObjectIDs:(NSArray *)objectIDs
                             type:(int)changeType
                       tombstones:(NSDictionary *)tombstones
                          context:(NSManagedObjectContext *)context
                            error:(NSError **)error {
   if(!_historyTracking || [objectIDs count]==0)
    return YES;

   long long transactionID=[self _recordHistoryTransactionWithContext:context error:error];

   if(transactionID==0)
    return NO;

   for(NSManagedObjectID *objectID in objectIDs)
    if(![self _recordHistoryChangeInTransaction:transactionID
                                           type:changeType
                                         entity:[objectID entity]
                                     primaryKey:primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID])
                              updatedProperties:nil
                                      tombstone:[tombstones objectForKey:objectID]
                                          error:error])
     return NO;

   return YES;
}

/* The tombstones for rows about to be deleted, keyed by object ID; empty
   when no entity involved preserves anything. */
-(NSDictionary *)_tombstonesForObjectIDs:(NSArray *)objectIDs {
   NSMutableDictionary *tombstones=[NSMutableDictionary dictionary];

   if(!_historyTracking)
    return tombstones;

   for(NSManagedObjectID *objectID in objectIDs){
    NSEntityDescription *entity=[objectID entity];
    BOOL                 wanted=NO;

    for(NSAttributeDescription *attribute in [[entity attributesByName] allValues])
     if([attribute preservesValueInHistoryOnDeletion]){
      wanted=YES;
      break;
     }

    if(!wanted)
     continue;

    NSIncrementalStoreNode *node=[self _newNodeForObjectID:objectID error:NULL];

    if(node==nil)
     continue;

    NSMutableDictionary *values=[NSMutableDictionary dictionary];
    NSDictionary        *attributes=[entity attributesByName];

    for(NSString *name in attributes){
     id value=[node valueForPropertyDescription:[attributes objectForKey:name]];

     if(value!=nil && value!=[NSNull null])
      [values setObject:value forKey:name];
    }
    [node release];

    NSData *tombstone=[self _tombstoneForEntity:entity values:values];

    if(tombstone!=nil)
     [tombstones setObject:tombstone forKey:objectID];
   }

   return tombstones;
}

-(NSPersistentHistoryTransaction *)_transactionFromRow:(NSDictionary *)row changes:(NSArray *)changes {
   return [NSPersistentHistoryTransaction transactionWithNumber:[[row objectForKey:@"number"] longLongValue]
                                                      timestamp:[row objectForKey:@"timestamp"]
                                                         author:[row objectForKey:@"author"]
                                                    contextName:[row objectForKey:@"contextName"]
                                                      processID:[row objectForKey:@"processID"]
                                                       bundleID:[row objectForKey:@"bundleID"]
                                                storeIdentifier:[self identifier]
                                                        changes:changes];
}

-(id)_executeHistoryRequest:(NSPersistentHistoryChangeRequest *)request error:(NSError **)error {
   if(!historySupportedByFramework()){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:@"Persistent history needs FreeCoreData: no public API says whether a history request is a fetch or a purge, nor what it is anchored to." forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   if(!_historyTracking){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:@"Persistent history tracking is not enabled on this store (NSPersistentHistoryTrackingKey)." forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   /* Resolve the anchor to either a transaction number or a timestamp. */
   long long anchorNumber=0;
   NSDate   *anchorDate=[request anchorDate];
   BOOL      byDate=(anchorDate!=nil);

   if(!byDate){
    if([request anchorTransactionNumber]>=0)
     anchorNumber=[request anchorTransactionNumber];
    else if([request token]!=nil)
     anchorNumber=[[request token] transactionNumberForStoreIdentifier:[self identifier]];
   }

   NSString *transactionCondition;

   if([request isPurgeRequest]){
    /* A purge removes strictly older transactions; the anchor's own
       transaction survives. */
    transactionCondition=byDate
        ?[NSString stringWithFormat:@"\"ZTIMESTAMP\" < %.17g",[anchorDate timeIntervalSinceReferenceDate]]
        :[NSString stringWithFormat:@"\"Z_PK\" < %lld",anchorNumber];

    if(![self command:[NSString stringWithFormat:@"DELETE FROM \"Z_ACHANGE\" WHERE \"ZTRANSACTIONID\" IN (SELECT \"Z_PK\" FROM \"Z_ATRANSACTION\" WHERE %@)",transactionCondition] parameters:nil error:error])
     return nil;
    if(![self command:[NSString stringWithFormat:@"DELETE FROM \"Z_ATRANSACTION\" WHERE %@",transactionCondition] parameters:nil error:error])
     return nil;

    return [[[CDPersistentHistoryResult alloc] initWithValue:[NSNumber numberWithBool:YES] type:NSPersistentHistoryResultTypeStatusOnly] autorelease];
   }

   /* The predicate-filtered flavor: the attached fetch request names one of
      the two synthetic history entities, and its predicate is evaluated
      against the materialized transaction/change objects, whose accessors
      are that entity's property names. */
   NSFetchRequest *filter=[request fetchRequest];
   BOOL            filtersTransactions=NO,filtersChanges=NO;

   if(filter!=nil){
    NSEntityDescription *filterEntity=[filter entity];

    if(filterEntity==[NSPersistentHistoryTransaction entityDescription])
     filtersTransactions=YES;
    else if(filterEntity==[NSPersistentHistoryChange entityDescription])
     filtersChanges=YES;
    else {
     if(error!=NULL)
      *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:@"fetchHistoryWithFetchRequest: requires a fetch request built on +[NSPersistentHistoryTransaction entityDescription] or +[NSPersistentHistoryChange entityDescription]." forKey:NSLocalizedDescriptionKey]];
     return nil;
    }

    /* Sort descriptors raise, as they do on Apple: results come back in
       transaction order. */
    if([[filter sortDescriptors] count]>0)
     [NSException raise:NSInvalidArgumentException
                 format:@"keypath %@ not found in entity TRANSACTION (history fetch requests do not support sort descriptors, matching Apple CoreData)",[[[filter sortDescriptors] objectAtIndex:0] key]];
   }

   NSPersistentHistoryResultType resultType=[request resultType];

   transactionCondition=byDate
       ?[NSString stringWithFormat:@"\"ZTIMESTAMP\" > %.17g",[anchorDate timeIntervalSinceReferenceDate]]
       :[NSString stringWithFormat:@"\"Z_PK\" > %lld",anchorNumber];

   id<CDSQLResult> result=[self execute:[NSString stringWithFormat:@"SELECT \"Z_PK\", \"ZTIMESTAMP\", \"ZAUTHOR\", \"ZCONTEXTNAME\", \"ZPROCESSID\", \"ZBUNDLEID\" FROM \"Z_ATRANSACTION\" WHERE %@ ORDER BY \"Z_PK\"",transactionCondition] parameters:nil error:error];

   if(result==nil)
    return nil;

   /* The rows are kept as they are read, and each transaction is built once
      its changes are in hand: a transaction adopts its changes when it is
      made, which is what wires up their -transaction back-pointers. */
   NSMutableArray *transactionRows=[NSMutableArray array];
   int             i,rowCount=(int)[result rowCount];

   for(i=0;i<rowCount;i++){
    NSString *(^text)(int)=^NSString *(int column){
      return [result isNullAtRow:i column:column]?nil:[result stringAtRow:i column:column];
     };
    NSMutableDictionary *row=[NSMutableDictionary dictionary];

    [row setObject:[NSNumber numberWithLongLong:[result longLongAtRow:i column:0]] forKey:@"number"];
    [row setObject:[NSDate dateWithTimeIntervalSinceReferenceDate:[result doubleAtRow:i column:1]] forKey:@"timestamp"];
    if(text(2)!=nil) [row setObject:text(2) forKey:@"author"];
    if(text(3)!=nil) [row setObject:text(3) forKey:@"contextName"];
    if(text(4)!=nil) [row setObject:text(4) forKey:@"processID"];
    if(text(5)!=nil) [row setObject:text(5) forKey:@"bundleID"];

    [transactionRows addObject:row];
   }

   
   /* A transaction-entity predicate is asked of a transaction, so those are
      built up front (without changes) to be filtered; the ones that survive
      are rebuilt below with whatever changes are wanted. */
   NSMutableArray *transactions=[NSMutableArray array];

   for(NSDictionary *row in transactionRows)
    [transactions addObject:[self _transactionFromRow:row changes:nil]];

   /* A transaction-entity predicate keeps whole transactions. */
   if(filtersTransactions && [filter predicate]!=nil){
    NSMutableArray *keptRows=[NSMutableArray array];
    NSUInteger      index=0;

    for(NSPersistentHistoryTransaction *transaction in transactions){
     if([[filter predicate] evaluateWithObject:transaction])
      [keptRows addObject:[transactionRows objectAtIndex:index]];
     index++;
    }

    transactionRows=keptRows;
    transactions=[NSMutableArray array];

    for(NSDictionary *row in transactionRows)
     [transactions addObject:[self _transactionFromRow:row changes:nil]];
   }

   BOOL wantsChanges=filtersChanges ||
       (resultType==NSPersistentHistoryResultTypeTransactionsAndChanges ||
        resultType==NSPersistentHistoryResultTypeChangesOnly ||
        resultType==NSPersistentHistoryResultTypeObjectIDs);

   NSDictionary   *entitiesByName=[[[self persistentStoreCoordinator] managedObjectModel] entitiesByName];
   NSMutableArray *keptTransactions=wantsChanges?[NSMutableArray array]:transactions;
   NSMutableArray *allChanges=[NSMutableArray array];
   NSMutableArray *allObjectIDs=[NSMutableArray array];

   if(wantsChanges)
   for(NSDictionary *row in transactionRows){
    id<CDSQLResult> changeResult=[self execute:@"SELECT \"Z_PK\", \"ZCHANGETYPE\", \"ZENTITY\", \"ZENTITYPK\", \"ZUPDATEDPROPERTIES\", \"ZTOMBSTONE\" FROM \"Z_ACHANGE\" WHERE \"ZTRANSACTIONID\" = $1 ORDER BY \"Z_PK\"" parameters:[NSArray arrayWithObject:[NSString stringWithFormat:@"%lld",[[row objectForKey:@"number"] longLongValue]]] error:error];

    if(changeResult==nil)
     return nil;

    NSMutableArray *changes=[NSMutableArray array];
    int             j,changeCount=(int)[changeResult rowCount];

    for(j=0;j<changeCount;j++){
     NSString            *entityName=[changeResult isNullAtRow:j column:2]?nil:[changeResult stringAtRow:j column:2];
     NSEntityDescription *entity=(entityName!=nil)?[entitiesByName objectForKey:entityName]:nil;

     if(entity==nil)
      continue;   /* recorded against an entity the current model lacks */

     NSManagedObjectID *objectID=[[self newObjectIDForEntity:entity referenceObject:referenceObjectForPrimaryKey([changeResult longLongAtRow:j column:3])] autorelease];
     NSMutableSet      *updatedProperties=nil;

     if(![changeResult isNullAtRow:j column:4]){
      NSDictionary *propertiesByName=[entity propertiesByName];

      updatedProperties=[NSMutableSet set];
      for(NSString *name in [[changeResult stringAtRow:j column:4] componentsSeparatedByString:@","]){
       NSPropertyDescription *property=[propertiesByName objectForKey:name];

       if(property!=nil)
        [updatedProperties addObject:property];
      }
     }

     NSDictionary *tombstone=nil;

     if(![changeResult isNullAtRow:j column:5]){
      NSData *data=[changeResult dataAtRow:j column:5];

      if([data length]>0)
       tombstone=[NSPersistentHistoryChange tombstoneWithData:data];
     }

     NSPersistentHistoryChange *change=[NSPersistentHistoryChange
         changeWithID:[changeResult longLongAtRow:j column:0]
                 type:(NSPersistentHistoryChangeType)[changeResult longLongAtRow:j column:1]
             objectID:objectID
    updatedProperties:updatedProperties
            tombstone:tombstone];

     /* A change-entity predicate keeps individual changes. */
     if(filtersChanges && [filter predicate]!=nil && ![[filter predicate] evaluateWithObject:change])
      continue;

     [changes addObject:change];
     [allObjectIDs addObject:objectID];
    }

    
    /* A change-filtered transaction with nothing left is dropped. */
    if(filtersChanges && [changes count]==0)
     continue;

    /* Only a transactions-shaped result ties changes to their transaction:
       the back-pointer is unretained, so a flat changes result leaves it
       nil. */
    BOOL adopts=(resultType==NSPersistentHistoryResultTypeTransactionsAndChanges && !filtersChanges);

    [allChanges addObjectsFromArray:changes];
    [keptTransactions addObject:[self _transactionFromRow:row changes:adopts?changes:nil]];
   }

   /* A Change-entity fetch request answers the matching changes themselves,
      not transactions. */
   BOOL flatChanges=filtersChanges || (resultType==NSPersistentHistoryResultTypeChangesOnly);

   /* The fetch request's limit/offset apply to the result's top-level
      collection. */
   if(filter!=nil){
    NSMutableArray *topLevel=flatChanges?allChanges:keptTransactions;
    NSUInteger      offset=[filter fetchOffset];
    NSUInteger      limit=[filter fetchLimit];

    if(offset>0 || limit>0){
     if(offset>[topLevel count])
      offset=[topLevel count];

     NSUInteger length=[topLevel count]-offset;

     if(limit>0 && limit<length)
      length=limit;
     topLevel=[[[topLevel subarrayWithRange:NSMakeRange(offset,length)] mutableCopy] autorelease];
    }

    if(flatChanges)
     allChanges=topLevel;
    else
     keptTransactions=topLevel;
   }

   switch(resultType){
    case NSPersistentHistoryResultTypeStatusOnly:
     return [[[CDPersistentHistoryResult alloc] initWithValue:[NSNumber numberWithBool:YES] type:resultType] autorelease];
    case NSPersistentHistoryResultTypeCount:
     return [[[CDPersistentHistoryResult alloc] initWithValue:[NSNumber numberWithUnsignedInteger:flatChanges?[allChanges count]:[keptTransactions count]] type:resultType] autorelease];
    case NSPersistentHistoryResultTypeObjectIDs:
     return [[[CDPersistentHistoryResult alloc] initWithValue:allObjectIDs type:resultType] autorelease];
    case NSPersistentHistoryResultTypeChangesOnly:
     return [[[CDPersistentHistoryResult alloc] initWithValue:allChanges type:resultType] autorelease];
    case NSPersistentHistoryResultTypeTransactionsOnly:
     return [[[CDPersistentHistoryResult alloc] initWithValue:keptTransactions type:resultType] autorelease];
    default:
     return [[[CDPersistentHistoryResult alloc] initWithValue:flatChanges?allChanges:keptTransactions type:NSPersistentHistoryResultTypeTransactionsAndChanges] autorelease];
   }
}

/* ------------------------------------------------------------------ */
#pragma mark - Faulting
/* ------------------------------------------------------------------ */

-(long long)_entityIDOfRowWithPrimaryKey:(long long)primaryKey inTable:(NSString *)table {
   NSString *sql=[NSString stringWithFormat:@"SELECT \"Z_ENT\" FROM %@ WHERE \"Z_PK\" = %lld",quoted(table),primaryKey];
   id<CDSQLResult> result=[self execute:sql parameters:nil error:NULL];

   if(result==nil)
    return 0;

   long long entityID=((int)[result rowCount]>0 && ![result isNullAtRow:0 column:0])?[result longLongAtRow:0 column:0]:0;

   
   return entityID;
}

/* The key under which a row's version is remembered.  Object IDs cannot
   serve: a store hands out canonical instances, but an ID that reached the
   context from another coordinator is a different object with the same
   meaning, and identity would then miss.  The row's table and primary key
   identify it exactly. */
-(NSString *)_versionKeyForObjectID:(NSManagedObjectID *)objectID {
   return [NSString stringWithFormat:@"%@/%lld",
                                     tableNameForEntity([objectID entity]),
                                     primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID])];
}

/* The object ID for a row whose Z_ENT is already known, which is how the
   relationship queries below avoid a round trip per row. */
-(NSManagedObjectID *)_objectIDForPrimaryKey:(long long)primaryKey entityID:(long long)entityID declaredDestination:(NSEntityDescription *)declaredDestination {
   NSEntityDescription *entity=(entityID!=0)?[self _entityForEntityID:entityID]:nil;

   if(entity==nil)
    entity=declaredDestination;

   return [[self newObjectIDForEntity:entity referenceObject:referenceObjectForPrimaryKey(primaryKey)] autorelease];
}

-(NSManagedObjectID *)_objectIDForPrimaryKey:(long long)primaryKey declaredDestination:(NSEntityDescription *)declaredDestination {
   /* Only an entity that has subentities shares its table with rows of
      another concrete entity.  Without them the declared destination is
      already exact, and asking the database which entity a row belongs to
      would be a query per row for an answer that cannot vary. */
   if([[declaredDestination subentities] count]==0)
    return [[self newObjectIDForEntity:declaredDestination referenceObject:referenceObjectForPrimaryKey(primaryKey)] autorelease];

   return [self _objectIDForPrimaryKey:primaryKey
                              entityID:[self _entityIDOfRowWithPrimaryKey:primaryKey inTable:tableNameForEntity(declaredDestination)]
                   declaredDestination:declaredDestination];
}

-(NSIncrementalStoreNode *)newValuesForObjectWithID:(NSManagedObjectID *)objectID withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   return [self _newNodeForObjectID:objectID error:error];
}

/* The properties a row holds a column for - attributes and to-ones - in
   the order they are selected after "Z_OPT". */
static NSArray *rowNamesOfProperties(NSDictionary *properties){
   NSMutableArray *names=[NSMutableArray array];

   for(NSString *name in [[properties allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    NSPropertyDescription *property=[properties objectForKey:name];

    if([property isKindOfClass:[NSAttributeDescription class]] ||
       ([property isKindOfClass:[NSRelationshipDescription class]] && ![(NSRelationshipDescription *)property isToMany]))
     [names addObject:name];
   }
   return names;
}

/* The node of objectID from row of result, whose column first is "Z_OPT"
   and those after it the columns of names. */
-(NSIncrementalStoreNode *)_newNodeForObjectID:(NSManagedObjectID *)objectID result:(id<CDSQLResult>)result row:(int)row first:(int)first names:(NSArray *)names properties:(NSDictionary *)properties {
   uint64_t             version=(uint64_t)[result longLongAtRow:row column:first];
   NSMutableDictionary *values=[NSMutableDictionary dictionary];
   NSUInteger           i,count=[names count];
   BOOL                 composites=NO;

   /* Remembered so that an update of this row can be made conditional on
      it still being the version this store handed out. */
   [_rowVersions setObject:[NSNumber numberWithUnsignedLongLong:version] forKey:[self _versionKeyForObjectID:objectID]];

   for(i=0;i<count;i++){
    NSString              *name=[names objectAtIndex:i];
    NSPropertyDescription *property=[properties objectForKey:name];
    int                    column=first+(int)(i+1);

    if([property isKindOfClass:[NSAttributeDescription class]]){
     id value=attributeValueFromResult(result,row,column,(NSAttributeDescription *)property);

     if(value!=nil && isCompositeLeafKey(name)){
      setCompositeLeafValue(values,name,value);
      composites=YES;
      continue;
     }
     if(value!=nil && attributeStoresExternally(property))
      value=[self _valueOfStoredExternalData:value];
     if(value!=nil)
      [values setObject:value forKey:name];
    }
    else if([result isNullAtRow:row column:column])
     [values setObject:[NSNull null] forKey:name];   /* none, not unknown */
    else
     [values setObject:[self _objectIDForPrimaryKey:[result longLongAtRow:row column:column] declaredDestination:[(NSRelationshipDescription *)property destinationEntity]] forKey:name];
   }

   /* A composite whose elements are all NULL has no dictionary: nil, as
      Apple's SQLite store reads it. */
   if(composites)
    for(NSString *name in [values allKeys])
     if([properties objectForKey:name]==nil)
      [values setObject:immutableCompositeValue([values objectForKey:name]) forKey:name];

   return [[NSIncrementalStoreNode alloc] initWithObjectID:objectID withValues:values version:version];
}

/* The body of -newValuesForObjectWithID:withContext:error:, reachable
   without a context: batch requests read stored rows with no context in
   hand, and that parameter is declared non-null. */
-(NSIncrementalStoreNode *)_newNodeForObjectID:(NSManagedObjectID *)objectID error:(NSError **)error {
   NSEntityDescription *entity=[objectID entity];
   NSDictionary        *properties=columnPropertiesForEntityChain(entity);
   long long            primaryKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID]);
   NSArray             *names=rowNamesOfProperties(properties);
   NSMutableArray      *selectColumns=[NSMutableArray arrayWithObject:@"\"Z_OPT\""];

   for(NSString *name in names)
    [selectColumns addObject:quoted(columnOf(entity,name))];

   NSString *sql=[NSString stringWithFormat:@"SELECT %@ FROM %@ WHERE \"Z_PK\" = %lld",[selectColumns componentsJoinedByString:@", "],quoted(tableNameForEntity(entity)),primaryKey];
   id<CDSQLResult> result=[self execute:sql parameters:nil error:error];

   if(result==nil)
    return nil;

   if((int)[result rowCount]==0){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSManagedObjectReferentialIntegrityError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"CoreData could not fulfill a fault for %@",objectID] forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   return [self _newNodeForObjectID:objectID result:result row:0 first:0 names:names properties:properties];
}

/* The rows of objectIDs, by ID, read a few hundred to a query.  The
   framework reads the rows of the faults a fetch found through this, and
   the batches of a fetch with a batch size, rather than one query per
   fault; it is not Apple's API, so Apple's framework never asks. */
-(NSDictionary *)_rowsForObjectIDs:(NSArray *)objectIDs {
   NSMutableDictionary *rows=[NSMutableDictionary dictionaryWithCapacity:[objectIDs count]];
   NSMutableDictionary *byEntity=[NSMutableDictionary dictionary];

   for(NSManagedObjectID *objectID in objectIDs){
    NSString       *name=[[objectID entity] name];
    NSMutableArray *list=[byEntity objectForKey:name];

    if(list==nil){
     list=[NSMutableArray array];
     [byEntity setObject:list forKey:name];
    }
    [list addObject:objectID];
   }

   for(NSString *entityName in byEntity){
    NSArray             *ids=[byEntity objectForKey:entityName];
    NSEntityDescription *entity=[[ids objectAtIndex:0] entity];
    NSDictionary        *properties=columnPropertiesForEntityChain(entity);
    NSArray             *names=rowNamesOfProperties(properties);
    NSMutableArray      *selectColumns=[NSMutableArray arrayWithObjects:@"\"Z_PK\"",@"\"Z_OPT\"",nil];
    NSMutableDictionary *byKey=[NSMutableDictionary dictionary];

    for(NSString *name in names)
     [selectColumns addObject:quoted(columnOf(entity,name))];
    for(NSManagedObjectID *objectID in ids)
     [byKey setObject:objectID forKey:[NSNumber numberWithLongLong:primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID])]];

    NSArray   *keys=[byKey allKeys];
    NSUInteger at;

    for(at=0;at<[keys count];at+=500){
     NSAutoreleasePool *pool=[NSAutoreleasePool new];
     NSArray           *chunk=[keys subarrayWithRange:NSMakeRange(at,MIN((NSUInteger)500,[keys count]-at))];
     NSString          *sql=[NSString stringWithFormat:@"SELECT %@ FROM %@ WHERE \"Z_PK\" IN (%@)",[selectColumns componentsJoinedByString:@", "],
                                                       quoted(tableNameForEntity(entity)),[chunk componentsJoinedByString:@", "]];
     id<CDSQLResult>    result=[self execute:sql parameters:nil error:NULL];
     int                row,count=(result!=nil)?(int)[result rowCount]:0;

     for(row=0;row<count;row++){
      NSManagedObjectID      *objectID=[byKey objectForKey:[NSNumber numberWithLongLong:[result longLongAtRow:row column:0]]];
      NSIncrementalStoreNode *node;

      if(objectID==nil)
       continue;
      node=[self _newNodeForObjectID:objectID result:result row:row first:1 names:names properties:properties];
      [rows setObject:node forKey:objectID];
      [node release];
     }
     [pool release];
    }
   }
   return rows;
}

-(unsigned long long)_writeGeneration {
   return _writeGeneration;
}

-(id)newValueForRelationship:(NSRelationshipDescription *)relationship forObjectWithID:(NSManagedObjectID *)objectID withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   long long            primaryKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID]);
   NSEntityDescription *destination=[relationship destinationEntity];

   if(![relationship isToMany]){
    /* The destination row's Z_ENT comes back with the foreign key, so
       resolving a subentity costs no second round trip. */
    NSString *sql=[NSString stringWithFormat:@"SELECT t.%@, d.\"Z_ENT\" FROM %@ t LEFT JOIN %@ d ON d.\"Z_PK\" = t.%@ WHERE t.\"Z_PK\" = %lld",
                                             quoted(columnOf([objectID entity],[relationship name])),
                                             quoted(tableNameForEntity([objectID entity])),
                                             quoted(tableNameForEntity(destination)),
                                             quoted(columnOf([objectID entity],[relationship name])),
                                             primaryKey];
    id<CDSQLResult> result=[self execute:sql parameters:nil error:error];

    if(result==nil)
     return nil;

    id value=[NSNull null];

    if((int)[result rowCount]>0 && ![result isNullAtRow:0 column:0])
     value=[self _objectIDForPrimaryKey:[result longLongAtRow:0 column:0]
                               entityID:[result isNullAtRow:0 column:1]?0:[result longLongAtRow:0 column:1]
                    declaredDestination:destination];

    
    return [value retain];
   }

   NSString *sql;

   /* Both shapes select the destination's Z_ENT alongside its key: without
      it, resolving the concrete entity of an inherited destination would
      cost one query per element - the fault for a 500-element relationship
      would be 501 round trips. */
   if(relationshipUsesJoinTable(relationship)){
    NSDictionary *join=[self _joinSpecForRelationship:relationship];
    NSString     *orderBy=[relationship isOrdered]
        ?[NSString stringWithFormat:@" ORDER BY j.%@",quoted(orderColumnForRelationship(relationship))]
        :@"";

    sql=[NSString stringWithFormat:@"SELECT j.%@, d.\"Z_ENT\" FROM %@ j JOIN %@ d ON d.\"Z_PK\" = j.%@ WHERE j.%@ = %lld%@",
                                   quoted([join objectForKey:@"destinationColumn"]),
                                   quoted([join objectForKey:@"table"]),
                                   quoted(tableNameForEntity(destination)),
                                   quoted([join objectForKey:@"destinationColumn"]),
                                   quoted([join objectForKey:@"ownerColumn"]),
                                   primaryKey,orderBy];
   }
   else {
    NSRelationshipDescription *inverse=[relationship inverseRelationship];
    NSString                  *orderBy=[relationship isOrdered]
        ?quoted(foreignKeyOrderColumn(relationship))
        :@"\"Z_PK\"";

    sql=[NSString stringWithFormat:@"SELECT \"Z_PK\", \"Z_ENT\" FROM %@ WHERE %@ = %lld%@ ORDER BY %@",
                                   quoted(tableNameForEntity(destination)),
                                   quoted(columnOfProperty(inverse)),
                                   primaryKey,[self _andOnlyRowsOfEntity:destination column:@"\"Z_ENT\""],orderBy];
   }

   id<CDSQLResult> result=[self execute:sql parameters:nil error:error];

   if(result==nil)
    return nil;

   NSMutableArray *objectIDs=[NSMutableArray array];
   int             i,count=(int)[result rowCount];

   for(i=0;i<count;i++)
    [objectIDs addObject:[self _objectIDForPrimaryKey:[result longLongAtRow:i column:0]
                                             entityID:[result isNullAtRow:i column:1]?0:[result longLongAtRow:i column:1]
                                  declaredDestination:destination]];

   
   return [[NSArray alloc] initWithArray:objectIDs];
}

/* ------------------------------------------------------------------ */
#pragma mark - Permanent IDs
/* ------------------------------------------------------------------ */

/* Reserves the next primary key by bumping Z_MAX on the root entity's
   Z_PRIMARYKEY row (subentities share the root's table and its key space).

   The SQLite store does this as an UPDATE followed by a SELECT, which is
   safe only because SQLite serializes writers.  RETURNING makes it one
   statement, so two connections cannot hand out the same key. */
/* Reserves count keys of entity's root's key space - an entity and its
   subentities draw from one - answering the first of the block, first
   to first+count-1, or 0.  One statement. */
-(long long)_reservePrimaryKeys:(long long)count forEntity:(NSEntityDescription *)entity error:(NSError **)error {
   long long last=[self allocatePrimaryKeys:count forRootEntityID:[self _entityIDForEntity:rootEntity(entity)] error:error];

   if(last<count){
    if(error!=NULL && *error==nil)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"No Z_PRIMARYKEY entry for entity %@",[entity name]] forKey:NSLocalizedDescriptionKey]];
    return 0;
   }
   return last-count+1;
}

/* The objects' keys, reserved a block for each root entity - one
   statement each - rather than one round trip and commit per object.
   With more than one root entity they are reserved in a transaction, so
   that on an error none is taken.  The context asks outside any of this
   store's own transactions. */
-(NSArray *)obtainPermanentIDsForObjects:(NSArray *)array error:(NSError **)error {
   NSMutableDictionary *byRoot=[NSMutableDictionary dictionary];
   NSMutableDictionary *keys=[NSMutableDictionary dictionary];

   for(NSManagedObject *object in array){
    NSNumber       *root=[NSNumber numberWithLongLong:[self _entityIDForEntity:rootEntity([object entity])]];
    NSMutableArray *objects=[byRoot objectForKey:root];

    if(objects==nil){
     objects=[NSMutableArray array];
     [byRoot setObject:objects forKey:root];
    }
    [objects addObject:object];
   }

   BOOL transaction=([byRoot count]>1);

   if(transaction && ![self command:@"BEGIN" parameters:nil error:error])
    return nil;

   for(NSNumber *root in byRoot){
    NSArray   *objects=[byRoot objectForKey:root];
    long long  first=[self _reservePrimaryKeys:(long long)[objects count] forEntity:[[objects objectAtIndex:0] entity] error:error];
    NSUInteger i;

    if(first==0){
     if(transaction)
      [self command:@"ROLLBACK" parameters:nil error:NULL];
     return nil;
    }
    for(i=0;i<[objects count];i++)
     [keys setObject:[NSNumber numberWithLongLong:first+(long long)i] forKey:[NSValue valueWithNonretainedObject:[objects objectAtIndex:i]]];
   }

   if(transaction && ![self command:@"COMMIT" parameters:nil error:error]){
    [self command:@"ROLLBACK" parameters:nil error:NULL];
    return nil;
   }

   NSMutableArray *result=[NSMutableArray arrayWithCapacity:[array count]];

   for(NSManagedObject *object in array){
    long long primaryKey=[[keys objectForKey:[NSValue valueWithNonretainedObject:object]] longLongValue];

    [result addObject:[[self newObjectIDForEntity:[object entity] referenceObject:referenceObjectForPrimaryKey(primaryKey)] autorelease]];
   }
   return result;
}

@end
