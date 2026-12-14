/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import "NSSQLitePersistentStore.h"
#import <CoreData/NSIncrementalStoreNode.h>
#import <CoreData/NSFetchIndexDescription.h>
#import <CoreData/NSFetchIndexElementDescription.h>
#import <CoreData/NSPersistentStoreCoordinator.h>
#import <CoreData/NSPersistentStoreRequest.h>
#import <CoreData/NSSaveChangesRequest.h>
#import <CoreData/NSBatchInsertRequest.h>
#import <CoreData/NSBatchUpdateRequest.h>
#import <CoreData/NSBatchDeleteRequest.h>
#import "NSBatchDeleteRequest-Private.h"
#import <CoreData/NSPersistentStoreResult.h>
#import "NSPersistentStoreResult-Private.h"
#import "NSPersistentHistory-Private.h"
#import <CoreData/NSFetchRequest.h>
#import "NSFetchRequest-Private.h"
#import <CoreData/NSManagedObjectModel.h>
#import <CoreData/NSManagedObjectContext.h>
#import <CoreData/NSManagedObject.h>
#import "NSManagedObject-Private.h"
#import <CoreData/NSMergePolicy.h>
#import <CoreData/NSManagedObjectID.h>
#import <CoreData/NSEntityDescription.h>
#import "NSEntityDescription-Private.h"
#import <CoreData/NSAttributeDescription.h>
#import "NSAttributeDescription-Private.h"
#import "NSDerivedAttributeDescription-Private.h"
#import <CoreData/NSCompositeAttributeDescription.h>
#import <CoreData/CDDistance.h>
#import <CoreData/NSRelationshipDescription.h>
#import <CoreData/CoreDataErrors.h>
#import "CoreDataUtilities.h"
#import "CDObjectConstants-Private.h"
#import <Foundation/Foundation.h>

#import <sqlite3.h>
#import <objc/runtime.h>
#import "CDExternalDataStore-Private.h"

#define DATABASE ((sqlite3 *)_database)

/* The value of Z_VERSION written by (and accepted from) this store; the
   same value Apple's SQLite store uses. */
enum { NSSQLitePersistentStoreMetadataVersion=1 };

/* ------------------------------------------------------------------ */
#pragma mark - Naming helpers (Apple-compatible schema names)
/* ------------------------------------------------------------------ */

/* Apple's SQLite store names entity tables Z<ENTITYNAME> and property
   columns Z<PROPERTYNAME>, both uppercased. */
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

/* The elements of a composite attribute that have columns, by the key
   path of each from the object, depth first: "location.latitude" ->
   latitude's description.  A composite within a composite is its own
   elements' columns, not one of its own. */
static void collectCompositeLeaves(NSCompositeAttributeDescription *composite,NSString *prefix,NSMutableArray *keys,NSMutableArray *elements){
   for(NSAttributeDescription *element in [composite elements]){
    NSString *key=[NSString stringWithFormat:@"%@.%@",prefix,[element name]];

    if([element isKindOfClass:[NSCompositeAttributeDescription class]])
     collectCompositeLeaves((NSCompositeAttributeDescription *)element,key,keys,elements);
    else {
     [keys addObject:key];
     [elements addObject:element];
    }
   }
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
       element alone, as Apple's are: "location.latitude" is ZLATITUDE. */
    NSMutableArray *keys=[NSMutableArray arrayWithObject:name];
    NSMutableArray *described=[NSMutableArray arrayWithObject:property];
    NSUInteger      i;

    if([property isKindOfClass:[NSCompositeAttributeDescription class]]){
     [keys removeAllObjects];
     [described removeAllObjects];
     collectCompositeLeaves((NSCompositeAttributeDescription *)property,name,keys,described);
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
     /* An element's entry says whose it is: the element has no entity. */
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

/* The columns of the table of entity's root, as Apple's store names them:
   one table holds an entity and all its subentities, and siblings may each
   declare a property of one name.  The first of them - in the table's
   entities depth first, siblings by name, each one's properties by name -
   is Z<NAME>, each later one the first of Z<NAME>1, Z<NAME>2, ... still
   free.  "byKey" is each column by "<declaring entity>.<property>",
   "list" the columns and their properties in that order.  Worked out once
   and kept on the root entity, a model in use being fixed. */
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

/* Reference objects are the plain "<Z_PK>" strings; the "p" seen in
   Apple's x-coredata://UUID/Entity/p<Z_PK> object ID URIs is added
   generically by -[NSManagedObjectID URIRepresentation] (verified on
   macOS: Apple prefixes every reference's description with "p" there).
   The parser tolerates a leading "p" for object IDs recreated from
   URIs written by older versions of this store. */
static long long primaryKeyFromReferenceObject(id referenceObject){
   NSString *string=[referenceObject description];

   if([string hasPrefix:@"p"])
    string=[string substringFromIndex:1];

   return [string longLongValue];
}

/* Made for every object a fetch or a save names: formatted by hand, as
   -stringWithFormat: costs several times as much. */
static NSString *referenceObjectForPrimaryKey(long long primaryKey){
   char buffer[24];
   int  length=snprintf(buffer,sizeof(buffer),"%lld",primaryKey);

   return [[[NSString alloc] initWithBytes:buffer length:(NSUInteger)length encoding:NSASCIIStringEncoding] autorelease];
}

/* ------------------------------------------------------------------ */
#pragma mark - SQLite helpers
/* ------------------------------------------------------------------ */

static NSError *sqliteError(sqlite3 *database,NSInteger code,NSString *message){
   NSString *reason=(database!=NULL)?[NSString stringWithUTF8String:sqlite3_errmsg(database)]:@"unknown SQLite error";
   NSString *description=[NSString stringWithFormat:@"%@: %@",message,reason];

   return [NSError errorWithDomain:NSCocoaErrorDomain code:code userInfo:[NSDictionary dictionaryWithObject:description forKey:NSLocalizedDescriptionKey]];
}

static BOOL executeSQL(sqlite3 *database,NSString *sql,NSError **error){
   char *errorMessage=NULL;

   if(sqlite3_exec(database,[sql UTF8String],NULL,NULL,&errorMessage)!=SQLITE_OK){
    if(error!=NULL){
     NSString *reason=(errorMessage!=NULL)?[NSString stringWithUTF8String:errorMessage]:@"unknown SQLite error";

     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"%@ failed: %@",sql,reason] forKey:NSLocalizedDescriptionKey]];
    }
    if(errorMessage!=NULL)
     sqlite3_free(errorMessage);
    return NO;
   }

   return YES;
}

static sqlite3_stmt *prepareStatement(sqlite3 *database,NSString *sql,NSError **error){
   sqlite3_stmt *statement=NULL;

   if(sqlite3_prepare_v2(database,[sql UTF8String],-1,&statement,NULL)!=SQLITE_OK){
    if(error!=NULL)
     *error=sqliteError(database,NSPersistentStoreOperationError,[NSString stringWithFormat:@"unable to prepare '%@'",sql]);
    return NULL;
   }

   return statement;
}

static BOOL tableExists(sqlite3 *database,NSString *name){
   sqlite3_stmt *statement=prepareStatement(database,@"SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",NULL);
   BOOL          result=NO;

   if(statement==NULL)
    return NO;

   sqlite3_bind_text(statement,1,[name UTF8String],-1,SQLITE_TRANSIENT);
   result=(sqlite3_step(statement)==SQLITE_ROW);
   sqlite3_finalize(statement);

   return result;
}

/* The hidden column keeping an ordered to-many's order, named with
   Apple's Z_FOK_ convention. */
static NSString *orderColumnForRelationship(NSRelationshipDescription *relationship){
   return [NSString stringWithFormat:@"Z_FOK_%@",[[relationship name] uppercaseString]];
}

/* Whether a relationship is its own inverse: "friends" whose inverse is
   "friends", which Core Data models and Xcode's editor offers.  Both
   sides of its join table are then the same relationship, so the names
   below, which are made from the relationship's, would collide. */
static BOOL relationshipIsReflexive(NSRelationshipDescription *relationship){
   NSRelationshipDescription *inverse=[relationship inverseRelationship];

   if(inverse==nil)
    return NO;

   return [[inverse name] isEqualToString:[relationship name]] &&
          [[[inverse entity] name] isEqualToString:[[relationship entity] name]];
}

/* The order column belonging to the side the member of a join row is on.
   That is the inverse relationship's column - except when a relationship
   is its own inverse, where Apple's name for the second column is
   FOK_REFLEXIVE, matching the REFLEXIVE it holds the order of. */
static NSString *memberOrderColumnForRelationship(NSRelationshipDescription *relationship){
   if(relationshipIsReflexive(relationship))
    return @"FOK_REFLEXIVE";

   return orderColumnForRelationship([relationship inverseRelationship]);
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

/* The SQL column type used in CREATE TABLE, mirroring Apple's choices. */
static NSString *sqlTypeForAttribute(NSAttributeDescription *attribute){
   switch([attribute attributeType]){
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
    case NSBooleanAttributeType:
     return @"INTEGER";
    case NSDoubleAttributeType:
    case NSFloatAttributeType:
     return @"FLOAT";
    case NSDecimalAttributeType:
     return @"DECIMAL";
    case NSStringAttributeType:
    case NSURIAttributeType:
     return @"VARCHAR";
    case NSUUIDAttributeType:
     return @"BLOB";
    case NSDateAttributeType:
     return @"TIMESTAMP";
    case NSBinaryDataAttributeType:
    case NSTransformableAttributeType:
    default:
     return @"BLOB";
   }
}

/* ------------------------------------------------------------------ */
#pragma mark - Distances
/* ------------------------------------------------------------------ */

/* cd_distance(latitude1, longitude1, latitude2, longitude2): CDDistanceBetween
   as SQL, registered on the store's connection so that a predicate over
   the distance of a point (CDDistance.h) is asked in the database, with the
   very arithmetic memory uses.  NULL when an argument is. */
static void sqliteDistanceFunction(sqlite3_context *context,int count,sqlite3_value **values){
   int i;

   for(i=0;i<4;i++)
    if(sqlite3_value_type(values[i])==SQLITE_NULL){
     sqlite3_result_null(context);
     return;
    }

   sqlite3_result_double(context,CDDistanceBetween(sqlite3_value_double(values[0]),sqlite3_value_double(values[1]),
                                                   sqlite3_value_double(values[2]),sqlite3_value_double(values[3])));
}

/* A number as SQL writes it, exactly; nil for one SQL has no literal for. */
static NSString *sqlDoubleLiteral(double value){
   if(!isfinite(value))
    return nil;
   return [NSString stringWithFormat:@"%.17g",value];
}

/* The bounds of the circle of radius metres around a point: the latitudes
   of its rows, into bounds[0..1], and their longitudes, into bounds[2..3],
   where there are any.  Slightly larger than the circle, so that rounding
   never leaves a row out; without longitudes (NO) where the circle reaches
   a pole or the 180th meridian.  Nothing (-1) where it covers the Earth. */
static int distanceBounds(double latitude,double longitude,double radius,double *bounds){
   double angle=radius/CDDistanceEarthRadius;

   if(!isfinite(angle) || angle<0 || angle>=M_PI/2 || !isfinite(latitude) || !isfinite(longitude))
    return -1;

   double degrees=180.0/M_PI;
   double margin=1e-9;
   double latitudeSpan=angle*degrees*(1+margin)+margin;

   bounds[0]=latitude-latitudeSpan;
   bounds[1]=latitude+latitudeSpan;
   if(bounds[0]<=-90 || bounds[1]>=90)
    return NO;

   double cosine=cos(latitude/degrees);
   double ratio=sin(angle)/cosine;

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
   added to a comparison that keeps only nearer ones, and a fetch index
   over the columns serves it.  nil where it covers the Earth. */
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

/* ------------------------------------------------------------------ */
#pragma mark - Arrays of values
/* ------------------------------------------------------------------ */

/* A Transformable attribute whose userInfo names an element type under
   CDArrayElementType holds an array of values of that type, which the
   store keeps as JSON text rather than as an archive, so that a predicate can
   ask inside it.  The marker is userInfo, which Apple's Core Data carries
   and ignores: there the attribute stays the archive it always was.  The
   element types are the attribute types, named as a model file names
   them.  The SQL stores in Backends/ do the same, as JSON of the same
   form, so that one model can be kept by any of them. */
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

static void bindAttributeValue(sqlite3_stmt *statement,int index,NSAttributeDescription *attribute,id value){
   if(value==nil || value==[NSNull null]){
    sqlite3_bind_null(statement,index);
    return;
   }

   /* An array of values is its JSON, as text. */
   NSAttributeType elementType=arrayElementType(attribute);

   if(elementType!=NSUndefinedAttributeType){
    NSString *json=JSONFromArrayValue(value,elementType);

    if(json==nil){
     NSLog(@"The value of %@ is not an array of %@ values: %@",[attribute name],[[attribute userInfo] objectForKey:CDArrayElementTypeKey],value);
     sqlite3_bind_null(statement,index);
    }
    else
     sqlite3_bind_text(statement,index,[json UTF8String],-1,SQLITE_TRANSIENT);
    return;
   }

   switch([attribute attributeType]){
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
     sqlite3_bind_int64(statement,index,[value longLongValue]);
     break;
    case NSBooleanAttributeType:
     sqlite3_bind_int64(statement,index,[value boolValue]?1:0);
     break;
    case NSDoubleAttributeType:
    case NSFloatAttributeType:
     sqlite3_bind_double(statement,index,[value doubleValue]);
     break;
    case NSDecimalAttributeType:
     sqlite3_bind_text(statement,index,[[value description] UTF8String],-1,SQLITE_TRANSIENT);
     break;
    case NSDateAttributeType:
     sqlite3_bind_double(statement,index,[value timeIntervalSinceReferenceDate]);
     break;
    case NSBinaryDataAttributeType:
     sqlite3_bind_blob(statement,index,[value bytes],(int)[value length],SQLITE_TRANSIENT);
     break;
    case NSTransformableAttributeType:
    default: {
     /* The value transformer (or the keyed-archiving default) produces
        the NSData blob that is stored; see NSAttributeDescription. */
     NSData *data=[attribute _dataFromTransformableValue:value];

     if(data==nil)
      sqlite3_bind_null(statement,index);
     else
      sqlite3_bind_blob(statement,index,[data bytes],(int)[data length],SQLITE_TRANSIENT);
     break;
    }
    case NSStringAttributeType:
     sqlite3_bind_text(statement,index,[[value description] UTF8String],-1,SQLITE_TRANSIENT);
     break;
    case NSUUIDAttributeType: {
     /* The 16 raw bytes, as Apple stores them. */
     uuid_t bytes;

     [(NSUUID *)value getUUIDBytes:bytes];
     sqlite3_bind_blob(statement,index,bytes,sizeof(bytes),SQLITE_TRANSIENT);
     break;
    }
    case NSURIAttributeType:
     sqlite3_bind_text(statement,index,[[(NSURL *)value absoluteString] UTF8String],-1,SQLITE_TRANSIENT);
     break;
   }
}

static id attributeValueFromColumn(sqlite3_stmt *statement,int index,NSAttributeDescription *attribute){
   if(sqlite3_column_type(statement,index)==SQLITE_NULL)
    return nil;

   NSAttributeType elementType=arrayElementType(attribute);

   if(elementType!=NSUndefinedAttributeType){
    /* An archive still, written before the attribute was marked. */
    if(sqlite3_column_type(statement,index)==SQLITE_BLOB)
     return [attribute _transformableValueFromData:[NSData dataWithBytes:sqlite3_column_blob(statement,index) length:sqlite3_column_bytes(statement,index)]];

    const unsigned char *text=sqlite3_column_text(statement,index);

    return (text!=NULL)?arrayValueFromJSON([NSString stringWithUTF8String:(const char *)text],elementType):nil;
   }

   switch([attribute attributeType]){
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
     return [NSNumber numberWithLongLong:sqlite3_column_int64(statement,index)];
    case NSBooleanAttributeType:
     return [NSNumber numberWithBool:sqlite3_column_int64(statement,index)!=0];
    case NSDoubleAttributeType:
     return [NSNumber numberWithDouble:sqlite3_column_double(statement,index)];
    case NSFloatAttributeType:
     return [NSNumber numberWithFloat:(float)sqlite3_column_double(statement,index)];
    case NSDecimalAttributeType: {
     const unsigned char *text=sqlite3_column_text(statement,index);

     return (text!=NULL)?[NSDecimalNumber decimalNumberWithString:[NSString stringWithUTF8String:(const char *)text]]:nil;
    }
    case NSDateAttributeType:
     return [NSDate dateWithTimeIntervalSinceReferenceDate:sqlite3_column_double(statement,index)];
    case NSBinaryDataAttributeType:
     return [NSData dataWithBytes:sqlite3_column_blob(statement,index) length:sqlite3_column_bytes(statement,index)];
    case NSTransformableAttributeType:
    default: {
     NSData *data=[NSData dataWithBytes:sqlite3_column_blob(statement,index) length:sqlite3_column_bytes(statement,index)];

     return [attribute _transformableValueFromData:data];
    }
    case NSStringAttributeType: {
     const unsigned char *text=sqlite3_column_text(statement,index);

     return (text!=NULL)?[NSString stringWithUTF8String:(const char *)text]:nil;
    }
    case NSUUIDAttributeType: {
     if(sqlite3_column_bytes(statement,index)==sizeof(uuid_t))
      return [[[NSUUID alloc] initWithUUIDBytes:sqlite3_column_blob(statement,index)] autorelease];

     const unsigned char *text=sqlite3_column_text(statement,index);

     return (text!=NULL)?[[[NSUUID alloc] initWithUUIDString:[NSString stringWithUTF8String:(const char *)text]] autorelease]:nil;
    }
    case NSURIAttributeType: {
     const unsigned char *text=sqlite3_column_text(statement,index);

     return (text!=NULL)?[NSURL URLWithString:[NSString stringWithUTF8String:(const char *)text]]:nil;
    }
   }
}

/* Reads the store metadata from the Z_METADATA table of an open database.
   Returns nil (with error set) when the table is missing or unreadable. */
/* The model a store's data conforms to, kept in the store itself, so a
   migration can find the model to migrate from when no bundle holds it -
   a model built in code is in no bundle at all.  Apple keeps one too, in
   Z_MODELCACHE, but its content is a private format of its own, so this
   is a table of this port's with an archive this port can read; neither
   framework reads the other's, and a store without one falls back to the
   bundles, which is what every store written before this had. */
static NSString * const CDModelCacheTable=@"Z_CDMODELCACHE";

static NSData *archivedModel(NSManagedObjectModel *model){
   if(model==nil)
    return nil;

   [NSPredicate class];   /* register the archive class aliases */
   [NSExpression class];

   return [NSKeyedArchiver archivedDataWithRootObject:model];
}

static NSManagedObjectModel *modelFromCache(sqlite3 *database){
   if(!tableExists(database,CDModelCacheTable))
    return nil;

   sqlite3_stmt         *statement=prepareStatement(database,[NSString stringWithFormat:@"SELECT Z_CONTENT FROM %@",CDModelCacheTable],NULL);
   NSManagedObjectModel *model=nil;

   if(statement==NULL)
    return nil;

   if(sqlite3_step(statement)==SQLITE_ROW && sqlite3_column_type(statement,0)==SQLITE_BLOB){
    NSData *data=[NSData dataWithBytes:sqlite3_column_blob(statement,0)
                                length:sqlite3_column_bytes(statement,0)];

    [NSPredicate class];
    [NSExpression class];

    NSKeyedUnarchiver *unarchiver=[[NSKeyedUnarchiver alloc] initForReadingWithData:data];

    @try {
     /* Retained before the unarchiver goes, autoreleased for the caller:
        -decodeObjectForKey: hands back nothing of its own. */
     model=[[[unarchiver decodeObjectForKey:@"root"] retain] autorelease];
    }
    @catch(NSException *exception){
     /* A blob this library cannot read is simply no cache. */
     model=nil;
    }
    [unarchiver release];

    if(![model isKindOfClass:[NSManagedObjectModel class]])
     model=nil;
   }
   sqlite3_finalize(statement);

   return model;
}

static BOOL writeModelCache(sqlite3 *database,NSManagedObjectModel *model,NSError **error){
   NSData *archive=archivedModel(model);

   if(archive==nil)
    return YES;   /* nothing to keep; the bundles are still there */

   if(!executeSQL(database,[NSString stringWithFormat:@"CREATE TABLE IF NOT EXISTS %@ (Z_CONTENT BLOB)",CDModelCacheTable],error))
    return NO;
   if(!executeSQL(database,[NSString stringWithFormat:@"DELETE FROM %@",CDModelCacheTable],error))
    return NO;

   sqlite3_stmt *statement=prepareStatement(database,[NSString stringWithFormat:@"INSERT INTO %@ (Z_CONTENT) VALUES (?)",CDModelCacheTable],error);

   if(statement==NULL)
    return NO;

   sqlite3_bind_blob(statement,1,[archive bytes],(int)[archive length],SQLITE_TRANSIENT);

   BOOL ok=(sqlite3_step(statement)==SQLITE_DONE);

   if(!ok && error!=NULL)
    *error=sqliteError(database,NSPersistentStoreSaveError,@"unable to keep the model in the store");
   sqlite3_finalize(statement);

   return ok;
}

static NSDictionary *readMetadata(sqlite3 *database,NSError **error){
   if(!tableExists(database,@"Z_METADATA")){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreInvalidTypeError userInfo:[NSDictionary dictionaryWithObject:@"The file is not a valid CoreData SQLite store (missing Z_METADATA)" forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   sqlite3_stmt *statement=prepareStatement(database,@"SELECT Z_UUID, Z_PLIST FROM Z_METADATA LIMIT 1",error);

   if(statement==NULL)
    return nil;

   NSMutableDictionary *result=[NSMutableDictionary dictionary];

   if(sqlite3_step(statement)==SQLITE_ROW){
    const unsigned char *uuid=sqlite3_column_text(statement,0);
    const void          *plistBytes=sqlite3_column_blob(statement,1);
    int                  plistLength=sqlite3_column_bytes(statement,1);

    if(plistBytes!=NULL && plistLength>0){
     NSData       *plistData=[NSData dataWithBytes:plistBytes length:plistLength];
     NSDictionary *plist=[NSPropertyListSerialization propertyListWithData:plistData options:NSPropertyListImmutable format:NULL error:NULL];

     if([plist isKindOfClass:[NSDictionary class]])
      [result addEntriesFromDictionary:plist];
    }

    if(uuid!=NULL)
     [result setObject:[NSString stringWithUTF8String:(const char *)uuid] forKey:NSStoreUUIDKey];
   }

   sqlite3_finalize(statement);

   [result setObject:NSSQLiteStoreType forKey:NSStoreTypeKey];

   return result;
}

/* Writes the store metadata into the Z_METADATA table.  The UUID and type
   are kept out of the property list because they are stored separately
   (UUID) or implied by the store class (type), matching Apple. */
static BOOL writeMetadata(sqlite3 *database,NSDictionary *metadata,NSError **error){
   NSMutableDictionary *plist=[NSMutableDictionary dictionaryWithDictionary:metadata];

   [plist removeObjectForKey:NSStoreUUIDKey];
   [plist removeObjectForKey:NSStoreTypeKey];

   NSData *plistData=[NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];

   if(plistData==nil)
    return NO;

   sqlite3_stmt *statement=prepareStatement(database,@"INSERT OR REPLACE INTO Z_METADATA (Z_VERSION, Z_UUID, Z_PLIST) VALUES (?, ?, ?)",error);

   if(statement==NULL)
    return NO;

   sqlite3_bind_int64(statement,1,NSSQLitePersistentStoreMetadataVersion);
   sqlite3_bind_text(statement,2,[[metadata objectForKey:NSStoreUUIDKey] UTF8String],-1,SQLITE_TRANSIENT);
   sqlite3_bind_blob(statement,3,[plistData bytes],(int)[plistData length],SQLITE_TRANSIENT);

   BOOL result=(sqlite3_step(statement)==SQLITE_DONE);

   sqlite3_finalize(statement);

   if(!result && error!=NULL)
    *error=sqliteError(database,NSPersistentStoreSaveError,@"unable to write store metadata");

   return result;
}

/* -- External binary data -------------------------------------------- */

/* A Binary Data attribute that allows external storage keeps every value
   with a byte in front, as Apple's store does: 1 and the bytes, or - for
   a value larger than 128 KiB - 2 and the name of a file in
   .<name>_SUPPORT/_EXTERNAL_DATA, a UUID ending in a NUL. */
enum {
   CDExternalMarkerInline=1,
   CDExternalMarkerReference=2,
   CDExternalDataThreshold=131072,
};

static BOOL attributeStoresExternally(NSPropertyDescription *property){
   return [property isKindOfClass:[NSAttributeDescription class]] &&
          [(NSAttributeDescription *)property attributeType]==NSBinaryDataAttributeType &&
          [(NSAttributeDescription *)property allowsExternalBinaryDataStorage];
}

NSString *CDSQLiteSupportDirectoryForStoreURL(NSURL *url){
   NSString *path=[url path];

   return [[path stringByDeletingLastPathComponent] stringByAppendingPathComponent:
              [NSString stringWithFormat:@".%@_SUPPORT",[[path lastPathComponent] stringByDeletingPathExtension]]];
}

/* The file name a stored reference holds, or nil when it holds none. */
static NSString *externalReferenceName(const void *bytes,NSUInteger length){
   const uint8_t *stored=bytes;
   NSUInteger     end=1;

   if(length<2 || stored[0]!=CDExternalMarkerReference)
    return nil;
   while(end<length && stored[end]!=0)
    end++;
   return [[[NSString alloc] initWithBytes:stored+1 length:end-1 encoding:NSASCIIStringEncoding] autorelease];
}

/* SQLite's own code for an error, in NSSQLiteErrorDomain. */
static NSError *sqliteFileError(int code,NSString *path,NSString *what){
   NSDictionary *userInfo=[NSDictionary dictionaryWithObjectsAndKeys:
                              [NSString stringWithFormat:@"%@: %@ (%s)",what,path,sqlite3_errstr(code)],NSLocalizedDescriptionKey,
                              path,NSFilePathErrorKey,nil];

   return [NSError errorWithDomain:NSSQLiteErrorDomain code:code userInfo:userInfo];
}

/* to made a copy of from, page for page. */
static int copyDatabase(sqlite3 *from,sqlite3 *to){
   sqlite3_backup *backup=sqlite3_backup_init(to,"main",from,"main");

   if(backup==NULL)
    return sqlite3_errcode(to);
   sqlite3_backup_step(backup,-1);
   return sqlite3_backup_finish(backup);
}

@implementation NSSQLitePersistentStore (CDStoreFiles)

+(BOOL)_destroyStoreAtURL:(NSURL *)url error:(NSError **)error {
   NSString      *path=[url path];
   NSFileManager *files=[NSFileManager defaultManager];

   if([files fileExistsAtPath:path]){
    sqlite3 *empty=NULL,*database=NULL;
    int      code=sqlite3_open(":memory:",&empty);

    if(code==SQLITE_OK)
     // SQLite takes a file name in UTF-8 everywhere; -fileSystemRepresentation is UTF-16 on Windows (so are all these opens).
     code=sqlite3_open_v2([path UTF8String],&database,SQLITE_OPEN_READWRITE,NULL);
    if(code==SQLITE_OK){
     sqlite3_busy_timeout(database,5000);
     code=copyDatabase(empty,database);
    }
    sqlite3_close(database);
    sqlite3_close(empty);
    if(code!=SQLITE_OK){
     if(error!=NULL)
      *error=sqliteFileError(code,path,@"unable to destroy the store");
     return NO;
    }
   }
   [files removeItemAtPath:CDSQLiteSupportDirectoryForStoreURL(url) error:NULL];
   return YES;
}

+(BOOL)_replaceStoreAtURL:(NSURL *)destination withStoreAtURL:(NSURL *)source error:(NSError **)error {
   NSFileManager *files=[NSFileManager defaultManager];
   sqlite3       *from=NULL,*to=NULL;
   int            code=sqlite3_open_v2([[source path] UTF8String],&from,SQLITE_OPEN_READONLY,NULL);

   if(code!=SQLITE_OK){
    sqlite3_close(from);
    if(error!=NULL)
     *error=sqliteFileError(code,[source path],@"unable to open the store to copy");
    return NO;
   }
   [files createDirectoryAtPath:[[destination path] stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:NULL];
   code=sqlite3_open_v2([[destination path] UTF8String],&to,SQLITE_OPEN_READWRITE|SQLITE_OPEN_CREATE,NULL);
   if(code==SQLITE_OK){
    sqlite3_busy_timeout(to,5000);
    code=copyDatabase(from,to);
   }
   sqlite3_close(to);
   sqlite3_close(from);
   if(code!=SQLITE_OK){
    if(error!=NULL)
     *error=sqliteFileError(code,[destination path],@"unable to replace the store");
    return NO;
   }

   NSString *support=CDSQLiteSupportDirectoryForStoreURL(destination);
   NSString *sourceSupport=CDSQLiteSupportDirectoryForStoreURL(source);

   [files removeItemAtPath:support error:NULL];
   if([files fileExistsAtPath:sourceSupport] && ![files copyItemAtPath:sourceSupport toPath:support error:error])
    return NO;
   return YES;
}

@end

/* What writing a row of an entity takes that is the same for every row,
   made once for each entity: the properties bound, in column order -
   attributes but generated columns, and to-ones - the ones of them kept
   externally, and the statements, prepared once and reset for each row
   rather than built and prepared again. */
@interface CDSQLiteRowLayout : NSObject {
@public
   NSArray      *properties;
   NSArray      *keys;   /* each property's key path from the object */
   NSArray      *externalAttributes;
   sqlite3_stmt *insert;
   sqlite3_stmt *update;
   sqlite3_stmt *updateAtVersion;
   sqlite3_stmt *readExternal;
}
@end

@implementation CDSQLiteRowLayout

-(void)finalizeStatements {
   sqlite3_finalize(insert);
   sqlite3_finalize(update);
   sqlite3_finalize(updateAtVersion);
   sqlite3_finalize(readExternal);
   insert=update=updateAtVersion=readExternal=NULL;
}

-(void)dealloc {
   [self finalizeStatements];
   [properties release];
   [keys release];
   [externalAttributes release];
   [super dealloc];
}

@end

@implementation NSSQLitePersistentStore

/* ------------------------------------------------------------------ */
#pragma mark - Lifecycle and metadata
/* ------------------------------------------------------------------ */

-initWithPersistentStoreCoordinator:(NSPersistentStoreCoordinator *)root configurationName:(NSString *)name URL:(NSURL *)url options:(NSDictionary *)options {
   if((self=[super initWithPersistentStoreCoordinator:root configurationName:name URL:url options:options])==nil)
    return nil;

   _database=NULL;
   _entityIDs=[[NSMutableDictionary alloc] init];
   _entityNamesByID=[[NSMutableDictionary alloc] init];

   return self;
}

/* The connection closes when the store leaves its coordinator, not when
   the store is deallocated, which may be much later (an autorelease pool
   can hold it): a removed store is not used again, and its file has to be
   free once it is gone - on Windows an open file can be neither deleted
   nor replaced, and a migration does both. */
-(void)willRemoveFromPersistentStoreCoordinator:(NSPersistentStoreCoordinator *)coordinator {
   if(_database!=NULL){
    /* Its statements first: a connection with statements still prepared
       on it does not close (SQLITE_BUSY), and its file stays open.  Each
       finalized here, not left to the row layouts' -dealloc, which comes
       only when nothing else (an autorelease pool) holds them. */
    for(CDSQLiteRowLayout *layout in [_rowLayouts objectEnumerator])
     [layout finalizeStatements];
    [_rowLayouts release];
    _rowLayouts=nil;
    sqlite3_close(DATABASE);
    _database=NULL;
   }
   [super willRemoveFromPersistentStoreCoordinator:coordinator];
}

-(void)dealloc {
   /* Its statements go before the connection they were prepared on. */
   [_rowLayouts release];
   _rowLayouts=nil;
   if(_database!=NULL)
    sqlite3_close(DATABASE);
   [_entityIDs release];
   [_entityNamesByID release];
   [_entityIDLists release];
   [_rtreeTables release];
   [_externalDataStore release];
   [_externalDataWritten release];
   [_externalDataReleased release];
   [super dealloc];
}

+(NSString *)type {
   return NSSQLiteStoreType;
}

-(NSString *)type {
   return NSSQLiteStoreType;
}

+(NSDictionary *)metadataForPersistentStoreWithURL:(NSURL *)url error:(NSError **)error {
   NSString *path=[url path];

   if(path==nil || ![[NSFileManager defaultManager] fileExistsAtPath:path]){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadNoSuchFileError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"No SQLite store found at %@",url] forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   sqlite3 *database=NULL;

   if(sqlite3_open_v2([path UTF8String],&database,SQLITE_OPEN_READONLY,NULL)!=SQLITE_OK){
    if(error!=NULL)
     *error=sqliteError(database,NSPersistentStoreOpenError,[NSString stringWithFormat:@"unable to open SQLite store at %@",path]);
    if(database!=NULL)
     sqlite3_close(database);
    return nil;
   }

   NSDictionary *result=readMetadata(database,error);

   sqlite3_close(database);

   return result;
}

/* The model the store at this URL was written with, or nil: what a
   migration needs when no bundle holds the source model. */
+(NSManagedObjectModel *)_cachedModelForPersistentStoreWithURL:(NSURL *)url options:(NSDictionary *)options {
   NSString *path=[url path];
   sqlite3  *database=NULL;

   if(path==nil || sqlite3_open_v2([path UTF8String],&database,SQLITE_OPEN_READONLY,NULL)!=SQLITE_OK){
    if(database!=NULL)
     sqlite3_close(database);
    return nil;
   }

   NSManagedObjectModel *model=modelFromCache(database);

   sqlite3_close(database);

   return model;
}

+(BOOL)setMetadata:(NSDictionary *)metadata forPersistentStoreWithURL:(NSURL *)url error:(NSError **)error {
   NSString *path=[url path];
   sqlite3  *database=NULL;

   if(path==nil || sqlite3_open_v2([path UTF8String],&database,SQLITE_OPEN_READWRITE,NULL)!=SQLITE_OK){
    if(error!=NULL)
     *error=sqliteError(database,NSPersistentStoreOpenError,[NSString stringWithFormat:@"unable to open SQLite store at %@",path]);
    if(database!=NULL)
     sqlite3_close(database);
    return NO;
   }

   BOOL result=writeMetadata(database,metadata,error);

   sqlite3_close(database);

   return result;
}

-(void)setMetadata:(NSDictionary *)value {
   [super setMetadata:value];

   /* Apple persists metadata changes to the Z_METADATA table; do so
      immediately so version stamps survive without an explicit save. */
   if(_database!=NULL && tableExists(DATABASE,@"Z_METADATA"))
    writeMetadata(DATABASE,[self metadata],NULL);
}

/* ------------------------------------------------------------------ */
#pragma mark - Entity/schema bookkeeping
/* ------------------------------------------------------------------ */

/* Entities managed by this store: the requested configuration (all model
   entities when the configuration is nil). */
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

/* Entity IDs of entity and all of its subentities (the Z_ENT values
   sharing the entity's root table). */
-(void)_collectEntityIDsOfEntity:(NSEntityDescription *)entity into:(NSMutableArray *)result {
   [result addObject:[NSNumber numberWithLongLong:[self _entityIDForEntity:entity]]];

   for(NSEntityDescription *subentity in [entity subentities])
    [self _collectEntityIDsOfEntity:subentity into:result];
}

/* " AND Z_ENT IN (...)" for an entity sharing its root's table, "" for a
   root: the rows of the table that are entity's.  Entities sharing a
   table may each have a column of one name - siblings each declaring a
   relationship of one name - so a foreign key's rows are only the
   destination's when they are of the destination's entities. */
-(NSString *)_onlyRowsOfEntity:(NSEntityDescription *)entity column:(NSString *)entityColumn {
   if(rootEntity(entity)==entity)
    return @"";

   /* An entity the store has no Z_ENT for has no rows to tell apart:
      "IN (0)" would match none and hide the ones there are. */
   if([_entityIDs objectForKey:[entity name]]==nil)
    return @"";

   NSString *list=[_entityIDLists objectForKey:[entity name]];

   if(list==nil){
    NSMutableArray *entityIDs=[NSMutableArray array];

    [self _collectEntityIDsOfEntity:entity into:entityIDs];
    list=[entityIDs componentsJoinedByString:@", "];
    if(_entityIDLists==nil)
     _entityIDLists=[[NSMutableDictionary alloc] init];
    [_entityIDLists setObject:list forKey:[entity name]];
   }
   return [NSString stringWithFormat:@" AND %@ IN (%@)",entityColumn,list];
}

/* Properties of entity including the ones inherited from superentities.
   Transient properties are never persisted, so they are left out. */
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

    if([property isKindOfClass:[NSCompositeAttributeDescription class]]){
     NSMutableArray *keys=[NSMutableArray array];
     NSMutableArray *elements=[NSMutableArray array];

     collectCompositeLeaves((NSCompositeAttributeDescription *)property,name,keys,elements);
     [result addEntriesFromDictionary:[NSDictionary dictionaryWithObjects:elements forKeys:keys]];
    }
    else
     [result setObject:property forKey:name];
   }
   return result;
}

/* Whether a name of columnPropertiesForEntityChain's is an element's key
   path: no property's own name has a dot. */
static BOOL isCompositeLeafKey(NSString *name){
   return [name rangeOfString:@"."].location!=NSNotFound;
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

/* Properties stored in the root table: all properties of every entity in
   the subtree rooted at entity. */
static void collectPropertiesOfEntitySubtree(NSEntityDescription *entity,NSMutableDictionary *result){
   for(NSPropertyDescription *property in [entity properties])
    if(![property isTransient] && [result objectForKey:[property name]]==nil)
     [result setObject:property forKey:[property name]];

   for(NSEntityDescription *subentity in [entity subentities])
    collectPropertiesOfEntitySubtree(subentity,result);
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

/* Describes the join table used by a many-to-many (or inverse-less
   to-many) relationship, from the point of view of the relationship's
   owner.  Both sides of a many-to-many relationship share one table; the
   canonical side is the one with the smaller entity ID (ties broken by
   relationship name). */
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

   /* The column holding an entity's primary keys is named with that
      entity's ID and the name of the relationship pointing at it. */
   if(inverse!=nil)
    ownerColumn=[NSString stringWithFormat:@"Z_%lld%@",ownerID,[[inverse name] uppercaseString]];
   else
    ownerColumn=[NSString stringWithFormat:@"Z_%lld%@",ownerID,[[owner name] uppercaseString]];

   destinationColumn=[NSString stringWithFormat:@"Z_%lld%@",destinationID,[[relationship name] uppercaseString]];

   /* A reflexive relationship has just computed the same name twice, the
      entity and the relationship being the same on both sides.  Apple
      calls the second column REFLEXIVE, so the pair reads
      (Z_1FRIENDS, REFLEXIVE) and a row still names an owner and a
      member. */
   if(relationshipIsReflexive(relationship))
    destinationColumn=@"REFLEXIVE";

   return [NSDictionary dictionaryWithObjectsAndKeys:table,@"table",ownerColumn,@"ownerColumn",destinationColumn,@"destinationColumn",nil];
}

/* Whether the to-many relationship is stored in a join table (rather than
   as a foreign key on the destination table). */
static BOOL relationshipUsesJoinTable(NSRelationshipDescription *relationship){
   NSRelationshipDescription *inverse=[relationship inverseRelationship];

   return [relationship isToMany] && (inverse==nil || [inverse isToMany]);
}

/* ------------------------------------------------------------------ */
#pragma mark - Schema creation and loading
/* ------------------------------------------------------------------ */

-(BOOL)_createSchema:(NSError **)error {
   NSArray        *entities=[self _storeEntities];
   NSMutableArray *sortedEntities=[NSMutableArray array];
   NSMutableDictionary *entitiesByName=[NSMutableDictionary dictionary];

   for(NSEntityDescription *entity in entities)
    [entitiesByName setObject:entity forKey:[entity name]];

   for(NSString *name in [[entitiesByName allKeys] sortedArrayUsingSelector:@selector(compare:)])
    [sortedEntities addObject:[entitiesByName objectForKey:name]];

   /* Entity IDs are assigned in name order, starting at 1, like Apple. */
   long long nextID=1;

   for(NSEntityDescription *entity in sortedEntities)
    [self _registerEntityID:nextID++ forName:[entity name]];

   if(!executeSQL(DATABASE,@"CREATE TABLE Z_METADATA (Z_VERSION INTEGER PRIMARY KEY, Z_UUID VARCHAR(255), Z_PLIST BLOB)",error))
    return NO;

   if(!writeModelCache(DATABASE,[[self persistentStoreCoordinator] managedObjectModel],error))
    return NO;

   if(!executeSQL(DATABASE,@"CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",error))
    return NO;

   for(NSEntityDescription *entity in sortedEntities){
    NSEntityDescription *superentity=[entity superentity];
    long long            superID=(superentity!=nil)?[self _entityIDForEntity:superentity]:0;
    sqlite3_stmt        *statement=prepareStatement(DATABASE,@"INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME, Z_SUPER, Z_MAX) VALUES (?, ?, ?, 0)",error);

    if(statement==NULL)
     return NO;

    sqlite3_bind_int64(statement,1,[self _entityIDForEntity:entity]);
    sqlite3_bind_text(statement,2,[[entity name] UTF8String],-1,SQLITE_TRANSIENT);
    sqlite3_bind_int64(statement,3,superID);

    BOOL ok=(sqlite3_step(statement)==SQLITE_DONE);

    sqlite3_finalize(statement);

    if(!ok){
     if(error!=NULL)
      *error=sqliteError(DATABASE,NSPersistentStoreOperationError,@"unable to populate Z_PRIMARYKEY");
     return NO;
    }
   }

   NSMutableSet   *createdJoinTables=[NSMutableSet set];
   NSMutableArray *joinTables=[NSMutableArray array];

   for(NSEntityDescription *entity in sortedEntities){
    /* One table per root entity holding the entire entity subtree. */
    if([entity superentity]==nil){
     NSMutableArray      *columns=[NSMutableArray arrayWithObjects:@"Z_PK INTEGER PRIMARY KEY",@"Z_ENT INTEGER",@"Z_OPT INTEGER",nil];

     for(NSArray *entry in [columnsOfTable(entity) objectForKey:@"list"]){
      NSString              *column=[entry objectAtIndex:0];
      NSPropertyDescription *property=[entry objectAtIndex:1];

      if([property isKindOfClass:[NSAttributeDescription class]]){
       /* A derived attribute that plainly copies another attribute of
          the same table is owned by SQLite as a stored generated
          column (and is omitted from INSERT/UPDATE statements).  All
          other derivation forms - string transforms (whose SQL
          UPPER()/LOWER() are ASCII-only, unlike NSString), now() and
          aggregates - are computed by the shared engine at save time
          and stored in plain columns. */
       NSString *generatedSource=nil;

       if([property isKindOfClass:[NSDerivedAttributeDescription class]])
        generatedSource=[(NSDerivedAttributeDescription *)property _generatedColumnSourceName];

       if(generatedSource!=nil)
        [columns addObject:[NSString stringWithFormat:@"\"%@\" %@ GENERATED ALWAYS AS (\"%@\") STORED",column,sqlTypeForAttribute((NSAttributeDescription *)property),columnOf([property entity],generatedSource)]];
       else
        [columns addObject:[NSString stringWithFormat:@"\"%@\" %@",column,sqlTypeForAttribute((NSAttributeDescription *)property)]];
      }
      else
       [columns addObject:[NSString stringWithFormat:@"\"%@\" INTEGER",column]];
     }

     /* An ordered foreign-key to-many keeps its order in a hidden
        Z_FOK_ column on the destination (many-side) table, as Apple
        does. */
     for(NSEntityDescription *other in sortedEntities)
      for(NSRelationshipDescription *incoming in [[other relationshipsByName] allValues])
       if([incoming isToMany] && [incoming isOrdered] &&
          !relationshipUsesJoinTable(incoming) &&
          rootEntity([incoming destinationEntity])==entity)
        [columns addObject:[NSString stringWithFormat:@"\"%@\" INTEGER",foreignKeyOrderColumn(incoming)]];

     NSString *sql=[NSString stringWithFormat:@"CREATE TABLE \"%@\" (%@)",tableNameForEntity(entity),[columns componentsJoinedByString:@", "]];

     if(!executeSQL(DATABASE,sql,error))
      return NO;
    }

    /* Join tables for many-to-many (and inverse-less to-many)
       relationships. */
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

     NSMutableString *joinColumns=[NSMutableString stringWithFormat:@"\"%@\" INTEGER, \"%@\" INTEGER",[join objectForKey:@"ownerColumn"],[join objectForKey:@"destinationColumn"]];

     /* Each ordered side of a many-to-many keeps its own order
        column. */
     if([relationship isOrdered])
      [joinColumns appendFormat:@", \"%@\" INTEGER",orderColumnForRelationship(relationship)];
     if([[relationship inverseRelationship] isOrdered])
      [joinColumns appendFormat:@", \"%@\" INTEGER",memberOrderColumnForRelationship(relationship)];

     NSString *sql=[NSString stringWithFormat:@"CREATE TABLE \"%@\" (%@, PRIMARY KEY (\"%@\", \"%@\"))",table,joinColumns,[join objectForKey:@"ownerColumn"],[join objectForKey:@"destinationColumn"]];

     if(!executeSQL(DATABASE,sql,error))
      return NO;
     [joinTables addObject:join];
    }
   }

   return [self _createIndexesForEntities:sortedEntities joinTables:joinTables error:error];
}

/* The indexes Apple's store creates with the schema, named as it names
   them:

     <join table>_<second column>_INDEX   on a join table's second column,
                                          then its first
     Z<ROOT>_Z_ENT_INDEX                  on the entity column of a table
                                          shared by subentities
     Z<ROOT>_Z<RELATIONSHIP>_INDEX        on each to-one's foreign key
     Z_<Entity>_<index name>              each fetch index of each entity,
                                          COLLATE BINARY ASC|DESC, with the
                                          partial predicate as its WHERE

   A fetch index that is only a to-one is its foreign key's index already,
   and Apple's store makes nothing more of it; nor of an R-tree index, on
   macOS.  An index this store cannot express - an element that is an
   expression, or a to-many - is left out rather than failing the store,
   and so is a partial predicate it cannot translate, the index then
   covering every row.  Like Apple's, indexes are made with the schema: a
   store that already exists keeps the ones it has. */
-(BOOL)_createIndexesForEntities:(NSArray *)entities joinTables:(NSArray *)joinTables error:(NSError **)error {
   for(NSDictionary *join in joinTables){
    NSString *table=[join objectForKey:@"table"];
    NSString *owner=[join objectForKey:@"ownerColumn"];
    NSString *destination=[join objectForKey:@"destinationColumn"];

    if(!executeSQL(DATABASE,[NSString stringWithFormat:@"CREATE INDEX IF NOT EXISTS %@_%@_INDEX ON %@ (%@, %@)",table,destination,table,destination,owner],error))
     return NO;
   }

   for(NSEntityDescription *entity in entities){
    if([entity superentity]!=nil)
     continue;

    NSString            *table=tableNameForEntity(entity);

    if([[entity subentities] count]>0 &&
       !executeSQL(DATABASE,[NSString stringWithFormat:@"CREATE INDEX IF NOT EXISTS %@_Z_ENT_INDEX ON %@ (Z_ENT)",table,table],error))
     return NO;

    for(NSArray *entry in [columnsOfTable(entity) objectForKey:@"list"]){
     NSString *column=[entry objectAtIndex:0];

     if(![[entry objectAtIndex:1] isKindOfClass:[NSRelationshipDescription class]])
      continue;

     if(!executeSQL(DATABASE,[NSString stringWithFormat:@"CREATE INDEX IF NOT EXISTS %@_%@_INDEX ON %@ (%@)",table,column,table,column],error))
      return NO;
    }
   }

   [_rtreeTables removeAllObjects];
   for(NSEntityDescription *entity in entities)
    for(NSFetchIndexDescription *index in [entity indexes]){
     NSString *sql=[self _createSQLForFetchIndex:index];

     if(sql!=nil && !executeSQL(DATABASE,sql,error))
      return NO;
     if(![self _createRTreeForFetchIndex:index error:error])
      return NO;
    }

   return YES;
}

/* A bound value of a translated predicate, written into the SQL: an index's
   WHERE clause cannot take parameters.  nil for one that has no literal. */
static NSString *sqlLiteralForBinding(NSDictionary *binding){
   NSPropertyDescription *property=[binding objectForKey:@"property"];
   id                     value=[binding objectForKey:@"value"];

   if(value==nil || value==[NSNull null])
    return @"NULL";
   if(![property isKindOfClass:[NSAttributeDescription class]])
    return [NSString stringWithFormat:@"%lld",[value longLongValue]];

   switch([(NSAttributeDescription *)property attributeType]){
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
     return [NSString stringWithFormat:@"%lld",[value longLongValue]];
    case NSBooleanAttributeType:
     return [value boolValue]?@"1":@"0";
    case NSDoubleAttributeType:
    case NSFloatAttributeType:
     return [NSString stringWithFormat:@"%.17g",[value doubleValue]];
    case NSDateAttributeType:
     return [NSString stringWithFormat:@"%.17g",[value timeIntervalSinceReferenceDate]];
    case NSStringAttributeType:
    case NSDecimalAttributeType:
     return [NSString stringWithFormat:@"'%@'",[[value description] stringByReplacingOccurrencesOfString:@"'" withString:@"''"]];
    default:
     return nil;
   }
}

-(NSString *)_createSQLForFetchIndex:(NSFetchIndexDescription *)index {
   NSEntityDescription *entity=[index entity];
   NSArray             *elements=[index elements];
   NSMutableArray      *columns=[NSMutableArray array];

   if([elements count]==0)
    return nil;

   for(NSFetchIndexElementDescription *element in elements){
    NSPropertyDescription *property=[element property];

    if([element collationType]!=NSFetchIndexElementTypeBinary)
     return nil;
    if([property isKindOfClass:[NSRelationshipDescription class]]){
     if([(NSRelationshipDescription *)property isToMany])
      return nil;
     if([elements count]==1)
      return nil; /* the foreign key's own index */
    }
    else if(![property isKindOfClass:[NSAttributeDescription class]] || [property isTransient])
     return nil;

    /* An element of a composite by its key path ("location.latitude"),
       whose column is the element's. */
    [columns addObject:[NSString stringWithFormat:@"%@ COLLATE BINARY %@",columnOf(entity,[element propertyName]),[element isAscending]?@"ASC":@"DESC"]];
   }

   NSString *table=tableNameForEntity(entity);
   NSString *sql=[NSString stringWithFormat:@"CREATE INDEX IF NOT EXISTS Z_%@_%@ ON %@ (%@)",[entity name],[index name],table,[columns componentsJoinedByString:@", "]];
   NSString *where=nil;

   if([index partialIndexPredicate]!=nil){
    NSMutableArray *bindings=[NSMutableArray array];
    NSString       *clause=[self _translatePredicate:[index partialIndexPredicate] entity:entity allowingSubqueries:NO bindings:bindings];

    /* Written the way Apple's store writes it: bare column names (the
       clause holds no literal yet, so every quote is an identifier's),
       then each parameter's value in its place. */
    clause=[clause stringByReplacingOccurrencesOfString:@"\"" withString:@""];
    for(NSDictionary *binding in bindings){
     NSString *literal=sqlLiteralForBinding(binding);
     NSRange   placeholder=[clause rangeOfString:@"?"];

     if(literal==nil || placeholder.location==NSNotFound){
      clause=nil;
      break;
     }
     clause=[clause stringByReplacingCharactersInRange:placeholder withString:literal];
    }
    where=clause;
   }

   if(where!=nil)
    sql=[sql stringByAppendingFormat:@" WHERE %@",where];

   return sql;
}

/* ------------------------------------------------------------------ */
#pragma mark - R-tree indexes
/* ------------------------------------------------------------------ */

/* A fetch index whose elements are R-tree ones is kept as SQLite keeps
   such an index: an R-tree, a virtual table named as the index would be
   (Z_<Entity>_<index name>), with a row of bounds for each row of the
   entity's table whose indexed columns all have values, kept by triggers.
   Apple's store on macOS makes none, and compares the columns as it would
   without one; this store makes it, and a fetch whose predicate bounds an
   indexed column, or keeps the points within a distance of one
   (CDDistance.h), looks in it first for the rows that may match.  The
   R-tree keeps 32-bit bounds rounded outward, so it never leaves a row
   out: the predicate still decides which match.  A SQLite without the
   R-tree module makes none, and its fetches compare the columns alone.

   Elements are attributes, or elements of a composite by their key paths
   (FreeCoreData's extension, NSFetchIndexElementDescription.h), up to the
   five dimensions an R-tree has. */
static id resolvedConstantValue(id value);
static NSArray *constantCollectionFromExpression(NSExpression *expression);
static BOOL isDistanceExpression(NSExpression *expression);

static NSString *rtreeTableName(NSFetchIndexDescription *index){
   return [NSString stringWithFormat:@"Z_%@_%@",[[index entity] name],[index name]];
}

/* The columns of an R-tree index, in the order of its elements; nil for
   an index that is not one, or that this store cannot keep. */
static NSArray *columnsOfRTreeIndex(NSFetchIndexDescription *index){
   NSArray        *elements=[index elements];
   NSMutableArray *columns=[NSMutableArray array];

   if([elements count]==0 || [elements count]>5)
    return nil;

   for(NSFetchIndexElementDescription *element in elements){
    NSPropertyDescription *property=[element property];

    if([element collationType]!=NSFetchIndexElementTypeRTree ||
       ![property isKindOfClass:[NSAttributeDescription class]] || [property isTransient])
     return nil;
    [columns addObject:columnOf([index entity],[element propertyName])];
   }
   return columns;
}

-(BOOL)_createRTreeForFetchIndex:(NSFetchIndexDescription *)index error:(NSError **)error {
   NSArray *columns=columnsOfRTreeIndex(index);

   if(columns==nil)
    return YES;

   NSString       *rtree=rtreeTableName(index);
   NSString       *table=tableNameForEntity([index entity]);
   NSMutableArray *dimensions=[NSMutableArray array];
   NSMutableArray *newBounds=[NSMutableArray array],*newPresent=[NSMutableArray array];
   NSMutableArray *rowBounds=[NSMutableArray array],*rowPresent=[NSMutableArray array];

   for(NSString *column in columns){
    [dimensions addObject:[NSString stringWithFormat:@"%@_MIN, %@_MAX",column,column]];
    [newBounds addObject:[NSString stringWithFormat:@"NEW.%@, NEW.%@",column,column]];
    [newPresent addObject:[NSString stringWithFormat:@"NEW.%@ IS NOT NULL",column]];
    [rowBounds addObject:[NSString stringWithFormat:@"%@, %@",column,column]];
    [rowPresent addObject:[NSString stringWithFormat:@"%@ IS NOT NULL",column]];
   }

   char *message=NULL;
   NSString *create=[NSString stringWithFormat:@"CREATE VIRTUAL TABLE IF NOT EXISTS %@ USING rtree(Z_PK, %@)",rtree,[dimensions componentsJoinedByString:@", "]];

   if(sqlite3_exec(DATABASE,[create UTF8String],NULL,NULL,&message)!=SQLITE_OK){
    BOOL withoutRTree=(message!=NULL && strstr(message,"no such module")!=NULL);

    sqlite3_free(message);
    if(withoutRTree)
     return YES;
    return executeSQL(DATABASE,create,error);
   }

   NSString *bounds=[newBounds componentsJoinedByString:@", "];
   NSString *present=[newPresent componentsJoinedByString:@" AND "];
   NSArray  *statements=[NSArray arrayWithObjects:
    [NSString stringWithFormat:@"CREATE TRIGGER IF NOT EXISTS %@_INSERT AFTER INSERT ON %@ FOR EACH ROW WHEN %@ "
                               @"BEGIN INSERT OR REPLACE INTO %@ VALUES (NEW.Z_PK, %@); END",rtree,table,present,rtree,bounds],
    [NSString stringWithFormat:@"CREATE TRIGGER IF NOT EXISTS %@_UPDATE AFTER UPDATE OF %@ ON %@ FOR EACH ROW "
                               @"BEGIN DELETE FROM %@ WHERE Z_PK=OLD.Z_PK; INSERT INTO %@ SELECT NEW.Z_PK, %@ WHERE %@; END",
                               rtree,[columns componentsJoinedByString:@", "],table,rtree,rtree,bounds,present],
    [NSString stringWithFormat:@"CREATE TRIGGER IF NOT EXISTS %@_DELETE AFTER DELETE ON %@ FOR EACH ROW "
                               @"BEGIN DELETE FROM %@ WHERE Z_PK=OLD.Z_PK; END",rtree,table,rtree],
    [NSString stringWithFormat:@"INSERT OR REPLACE INTO %@ SELECT Z_PK, %@ FROM %@ WHERE %@",
                               rtree,[rowBounds componentsJoinedByString:@", "],table,[rowPresent componentsJoinedByString:@" AND "]],
    nil];

   for(NSString *statement in statements)
    if(!executeSQL(DATABASE,statement,error))
     return NO;

   return YES;
}

/* Whether the R-tree of an index is in the store's database. */
-(BOOL)_hasRTreeNamed:(NSString *)name {
   NSNumber *known=[_rtreeTables objectForKey:name];

   if(known==nil){
    known=[NSNumber numberWithBool:tableExists(DATABASE,name)];
    if(_rtreeTables==nil)
     _rtreeTables=[[NSMutableDictionary alloc] init];
    [_rtreeTables setObject:known forKey:name];
   }
   return [known boolValue];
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
   those of the circle's box. */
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

/* The rows of entity's table an R-tree index of the entity (or of one it
   inherits from) finds within the bounds a predicate puts on its key
   paths, as a condition on the table; that of the index whose bounds are
   the most.  Only an index every key path of which the predicate bounds:
   a row without a value for one is not in the R-tree, yet may match a
   predicate that asks nothing of it.  nil when there is none. */
-(NSString *)_rtreeConditionForPredicate:(NSPredicate *)predicate entity:(NSEntityDescription *)entity {
   NSMutableDictionary *bounds=nil;
   NSString            *best=nil;
   NSUInteger           bestCount=0;
   NSEntityDescription *declaring;

   for(declaring=entity;declaring!=nil;declaring=[declaring superentity])
    for(NSFetchIndexDescription *index in [declaring indexes]){
     NSArray *columns=columnsOfRTreeIndex(index);

     if(columns==nil)
      continue;
     if(bounds==nil){
      bounds=[NSMutableDictionary dictionary];
      collectBoundsOfPredicate(predicate,bounds);
     }

     NSMutableArray *terms=[NSMutableArray array];
     NSUInteger      i;

     for(i=0;i<[columns count];i++){
      NSArray *range=[bounds objectForKey:[[[index elements] objectAtIndex:i] propertyName]];

      if(range==nil){
       [terms removeAllObjects];
       break;
      }

      NSString *column=[columns objectAtIndex:i];
      double    low=[[range objectAtIndex:0] doubleValue],high=[[range objectAtIndex:1] doubleValue];
      if(isfinite(low))
       [terms addObject:[NSString stringWithFormat:@"%@_MAX >= %@",column,sqlDoubleLiteral(low)]];
      if(isfinite(high))
       [terms addObject:[NSString stringWithFormat:@"%@_MIN <= %@",column,sqlDoubleLiteral(high)]];
     }

     if([terms count]>bestCount && [self _hasRTreeNamed:rtreeTableName(index)]){
      bestCount=[terms count];
      best=[NSString stringWithFormat:@"\"%@\".Z_PK IN (SELECT Z_PK FROM %@ WHERE %@)",tableNameForEntity(entity),rtreeTableName(index),[terms componentsJoinedByString:@" AND "]];
     }
    }

   return best;
}

/* The columns a table has. */
static NSSet *columnsOfExistingTable(sqlite3 *database,NSString *table){
   NSMutableSet *columns=[NSMutableSet set];
   sqlite3_stmt *statement=prepareStatement(database,[NSString stringWithFormat:@"PRAGMA table_info(\"%@\")",table],NULL);

   while(statement!=NULL && sqlite3_step(statement)==SQLITE_ROW)
    [columns addObject:[[NSString stringWithUTF8String:(const char *)sqlite3_column_text(statement,1)] uppercaseString]];
   sqlite3_finalize(statement);
   return columns;
}

/* A store made before columns were named as Apple's store names them kept
   siblings' properties of one name in one column, Z<NAME>, and an ordered
   to-many's order in Z_FOK_<to-many>.  Each column it lacks is added, with
   the values of its own entities' rows moved into it from the column they
   shared - those of the property's declaring entity and its subentities,
   by Z_ENT - and a foreign key's index made as the schema makes it.  A
   store that has its columns already, made since or upgraded before, is
   left as it is. */
-(BOOL)_upgradeColumnNames:(NSError **)error {
   if([self isReadOnly])
    return YES;

   NSMutableArray *statements=[NSMutableArray array];

   for(NSEntityDescription *entity in [self _storeEntities]){
    if([entity superentity]!=nil)
     continue;

    NSString *table=tableNameForEntity(entity);

    if(!tableExists(DATABASE,table))
     continue;

    NSSet *existing=columnsOfExistingTable(DATABASE,table);

    for(NSArray *entry in [columnsOfTable(entity) objectForKey:@"list"]){
     NSString              *column=[entry objectAtIndex:0];
     NSPropertyDescription *property=[entry objectAtIndex:1];
     NSString              *legacy=columnNameForProperty([property name]);

     if([entry count]>2)
      continue;   /* a composite's element: never named otherwise */
     if([existing containsObject:column] || ![existing containsObject:legacy])
      continue;
     if([property isKindOfClass:[NSDerivedAttributeDescription class]] &&
        [(NSDerivedAttributeDescription *)property _generatedColumnSourceName]!=nil)
      continue;   /* SQLite adds no stored generated column to a table */

     NSMutableArray *entityIDs=[NSMutableArray array];
     NSString       *type=[property isKindOfClass:[NSAttributeDescription class]]?sqlTypeForAttribute((NSAttributeDescription *)property):@"INTEGER";

     [self _collectEntityIDsOfEntity:declaringEntity([property entity],[property name]) into:entityIDs];
     [statements addObject:[NSString stringWithFormat:@"ALTER TABLE \"%@\" ADD COLUMN \"%@\" %@",table,column,type]];
     [statements addObject:[NSString stringWithFormat:@"UPDATE \"%@\" SET \"%@\" = \"%@\", \"%@\" = NULL WHERE Z_ENT IN (%@)",table,column,legacy,legacy,[entityIDs componentsJoinedByString:@", "]]];
     if([property isKindOfClass:[NSRelationshipDescription class]])
      [statements addObject:[NSString stringWithFormat:@"CREATE INDEX IF NOT EXISTS %@_%@_INDEX ON %@ (%@)",table,column,table,column]];
    }

    for(NSEntityDescription *other in [self _storeEntities])
     for(NSRelationshipDescription *incoming in [[other relationshipsByName] allValues]){
      if(![incoming isToMany] || ![incoming isOrdered] || relationshipUsesJoinTable(incoming) ||
         rootEntity([incoming destinationEntity])!=entity)
       continue;

      NSString *column=foreignKeyOrderColumn(incoming);
      NSString *legacy=legacyForeignKeyOrderColumn(incoming);

      if([existing containsObject:column] || ![existing containsObject:legacy])
       continue;

      NSMutableArray *entityIDs=[NSMutableArray array];

      [self _collectEntityIDsOfEntity:[incoming destinationEntity] into:entityIDs];
      [statements addObject:[NSString stringWithFormat:@"ALTER TABLE \"%@\" ADD COLUMN \"%@\" INTEGER",table,column]];
      [statements addObject:[NSString stringWithFormat:@"UPDATE \"%@\" SET \"%@\" = \"%@\" WHERE Z_ENT IN (%@)",table,column,legacy,[entityIDs componentsJoinedByString:@", "]]];
     }
   }

   if([statements count]==0)
    return YES;

   if(!executeSQL(DATABASE,@"BEGIN",error))
    return NO;
   for(NSString *statement in statements)
    if(!executeSQL(DATABASE,statement,error)){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return NO;
    }
   return executeSQL(DATABASE,@"COMMIT",error);
}

-(BOOL)_loadEntityIDs:(NSError **)error {
   sqlite3_stmt *statement=prepareStatement(DATABASE,@"SELECT Z_ENT, Z_NAME FROM Z_PRIMARYKEY",error);

   if(statement==NULL)
    return NO;

   while(sqlite3_step(statement)==SQLITE_ROW){
    long long            entityID=sqlite3_column_int64(statement,0);
    const unsigned char *name=sqlite3_column_text(statement,1);

    if(name!=NULL)
     [self _registerEntityID:entityID forName:[NSString stringWithUTF8String:(const char *)name]];
   }

   sqlite3_finalize(statement);

   return YES;
}

-(BOOL)loadMetadata:(NSError **)error {
   NSString *path=[[self URL] path];

   if(path==nil){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreInvalidTypeError userInfo:[NSDictionary dictionaryWithObject:@"NSSQLiteStoreType requires a file URL" forKey:NSLocalizedDescriptionKey]];
    return NO;
   }

   sqlite3 *database=NULL;

   if(sqlite3_open([path UTF8String],&database)!=SQLITE_OK){
    if(error!=NULL)
     *error=sqliteError(database,NSPersistentStoreOpenError,[NSString stringWithFormat:@"unable to open SQLite store at %@",path]);
    if(database!=NULL)
     sqlite3_close(database);
    return NO;
   }

   _database=database;
   sqlite3_create_function(DATABASE,"cd_distance",4,SQLITE_UTF8|SQLITE_DETERMINISTIC,NULL,sqliteDistanceFunction,NULL,NULL);

   /* More than one connection can serve the same store file - a second
      coordinator in this process, or another process entirely (the
      persistent-history arrangement).  A finite busy timeout makes an
      overlapping commit wait briefly instead of failing with
      SQLITE_BUSY. */
   sqlite3_busy_timeout(DATABASE,5000);

   id trackingOption=[[self options] objectForKey:NSPersistentHistoryTrackingKey];
   id postOption=[[self options] objectForKey:NSPersistentStoreRemoteChangeNotificationPostOptionKey];

   _historyTracking=[trackingOption respondsToSelector:@selector(boolValue)] && [trackingOption boolValue];
   _postsRemoteChangeNotification=[postOption respondsToSelector:@selector(boolValue)] && [postOption boolValue];

   if(tableExists(DATABASE,@"Z_METADATA")){
    NSDictionary *metadata=readMetadata(DATABASE,error);

    if(metadata==nil)
     return NO;

    [super setMetadata:metadata];

    /* A store written before this library kept the model, or by another
       framework: the model it is being opened with is the one its data
       conforms to - the coordinator has just checked that - so keep it,
       and a later migration will have it to migrate from.  Read-only
       stores stay as they are, and a failure here is not worth refusing
       to open a store that is otherwise fine. */
    if(![self isReadOnly] && !tableExists(DATABASE,CDModelCacheTable))
     writeModelCache(DATABASE,[[self persistentStoreCoordinator] managedObjectModel],NULL);

    /* Asked to: the file rebuilt, the space of deleted rows given back,
       as Apple's store does when it is added. */
    id vacuumOption=[[self options] objectForKey:NSSQLiteManualVacuumOption];

    if(![self isReadOnly] && [vacuumOption respondsToSelector:@selector(boolValue)] && [vacuumOption boolValue] &&
       !executeSQL(DATABASE,@"VACUUM",error))
     return NO;

    return [self _loadEntityIDs:error] && [self _upgradeColumnNames:error] && [self _convertArrayColumnsWithError:error] && [self _prepareHistoryTracking:error];
   }

   /* New (or empty) file: create the schema and stamp the metadata with
      the version hashes of the model in use, so compatibility can be
      checked when the store is reopened later.  Its pages are kept so
      that the space of deleted rows can be given back without rewriting
      the file - incremental auto-vacuum, as Apple's store creates its
      files; it can only be chosen before the first table. */
   if(!executeSQL(DATABASE,@"PRAGMA auto_vacuum = INCREMENTAL",error))
    return NO;

   if(!executeSQL(DATABASE,@"BEGIN",error))
    return NO;

   if(![self _createSchema:error]){
    executeSQL(DATABASE,@"ROLLBACK",NULL);
    return NO;
   }

   NSManagedObjectModel *model=[[self persistentStoreCoordinator] managedObjectModel];
   NSMutableDictionary  *versionHashes=[NSMutableDictionary dictionary];

   for(NSEntityDescription *entity in [self _storeEntities])
    [versionHashes setObject:[entity versionHash] forKey:[entity name]];

   NSDictionary *metadata=[NSDictionary dictionaryWithObjectsAndKeys:
                              NSSQLiteStoreType,NSStoreTypeKey,
                              [[NSUUID UUID] UUIDString],NSStoreUUIDKey,
                              versionHashes,NSStoreModelVersionHashesKey,
                              [[model versionIdentifiers] allObjects],NSStoreModelVersionIdentifiersKey,
                              [self _arrayColumns:nil],CDSQLiteArrayColumnsKey,
                              nil];

   [super setMetadata:metadata];

   if(!writeMetadata(DATABASE,metadata,error)){
    executeSQL(DATABASE,@"ROLLBACK",NULL);
    return NO;
   }

   if(!executeSQL(DATABASE,@"COMMIT",error)){
    executeSQL(DATABASE,@"ROLLBACK",NULL);
    return NO;
   }

   return [self _prepareHistoryTracking:error];
}

/* ------------------------------------------------------------------ */
#pragma mark - Arrays of values in the store
/* ------------------------------------------------------------------ */

/* Which columns hold arrays of values as JSON, and of which element type
   ("TABLE.COLUMN" -> "String"), as the metadata records them: what a
   column holds when the model no longer says, so that it can be read back
   into an archive.  The same key the SQL stores in Backends/ keep. */
static NSString * const CDSQLiteArrayColumnsKey=@"CDSQLArrayColumns";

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

/* The values of Transformable attributes brought into the form the model
   asks for: archives becoming the JSON of arrays of values when an
   attribute is marked as one, the JSON becoming archives again when the
   mark is taken away, and the JSON rewritten when the element type
   changes.  The mark is userInfo, which no version hash covers, so this is
   checked on every open; it rewrites what the store holds, so it is done
   only when the options allow migrating (NSMigratePersistentStoresAutomaticallyOption),
   and the store is refused otherwise. */
-(BOOL)_convertArrayColumnsWithError:(NSError **)error {
   NSMutableDictionary *transformable=[NSMutableDictionary dictionary];
   NSDictionary        *arrays=[self _arrayColumns:transformable];
   NSDictionary        *recorded=[[self metadata] objectForKey:CDSQLiteArrayColumnsKey];
   NSMutableArray      *work=[NSMutableArray array];

   if(![recorded isKindOfClass:[NSDictionary class]])
    recorded=[NSDictionary dictionary];

   for(NSString *column in [[transformable allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    id now=[arrays objectForKey:column],then=[recorded objectForKey:column];

    if(!(now==then || [now isEqual:then]))
     [work addObject:column];
   }

   if([work count]==0){
    if([arrays isEqualToDictionary:recorded] || [self isReadOnly])
     return YES;

    NSMutableDictionary *metadata=[NSMutableDictionary dictionaryWithDictionary:[self metadata]];

    [metadata setObject:arrays forKey:CDSQLiteArrayColumnsKey];
    [super setMetadata:metadata];
    return writeMetadata(DATABASE,metadata,error);
   }

   if([self isReadOnly] || ![[[self options] objectForKey:NSMigratePersistentStoresAutomaticallyOption] boolValue]){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreIncompatibleVersionHashError
                            userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"The model marks %@ differently as arrays of values than the store holds them.  Add the store with NSMigratePersistentStoresAutomaticallyOption to convert them.",[work componentsJoinedByString:@", "]]
                                                                 forKey:NSLocalizedDescriptionKey]];
    return NO;
   }

   if(!executeSQL(DATABASE,@"BEGIN",error))
    return NO;

   for(NSString *column in work){
    NSArray                *parts=[column componentsSeparatedByString:@"."];
    NSString               *table=[parts objectAtIndex:0],*name=[parts objectAtIndex:1];
    NSAttributeDescription *attribute=[transformable objectForKey:column];
    NSAttributeType         elementType=arrayElementType(attribute);
    NSAttributeType         fromType=arrayElementTypeNamed([recorded objectForKey:column]);
    NSMutableArray         *keys=[NSMutableArray array],*values=[NSMutableArray array];
    sqlite3_stmt           *select=prepareStatement(DATABASE,[NSString stringWithFormat:@"SELECT \"Z_PK\", \"%@\" FROM \"%@\" WHERE \"%@\" IS NOT NULL",name,table,name],error);

    if(fromType==NSUndefinedAttributeType)
     fromType=NSStringAttributeType;
    if(select==NULL){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return NO;
    }

    /* Read all, then write: an archive (a blob) or JSON (text), whichever
       the row holds. */
    while(sqlite3_step(select)==SQLITE_ROW){
     id value;

     if(sqlite3_column_type(select,1)==SQLITE_BLOB)
      value=[attribute _transformableValueFromData:[NSData dataWithBytes:sqlite3_column_blob(select,1) length:sqlite3_column_bytes(select,1)]];
     else
      value=arrayValueFromJSON([NSString stringWithUTF8String:(const char *)sqlite3_column_text(select,1)],fromType);

     if(value==nil || (elementType!=NSUndefinedAttributeType && JSONFromArrayValue(value,elementType)==nil)){
      if(error!=NULL)
       *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreIncompatibleSchemaError
                              userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"The value of %@ in row %lld cannot be converted.",column,sqlite3_column_int64(select,0)]
                                                                   forKey:NSLocalizedDescriptionKey]];
      sqlite3_finalize(select);
      executeSQL(DATABASE,@"ROLLBACK",NULL);
      return NO;
     }
     [keys addObject:[NSNumber numberWithLongLong:sqlite3_column_int64(select,0)]];
     [values addObject:value];
    }
    sqlite3_finalize(select);

    sqlite3_stmt *update=prepareStatement(DATABASE,[NSString stringWithFormat:@"UPDATE \"%@\" SET \"%@\" = ? WHERE \"Z_PK\" = ?",table,name],error);
    NSUInteger    i;

    if(update==NULL){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return NO;
    }
    for(i=0;i<[keys count];i++){
     sqlite3_reset(update);
     bindAttributeValue(update,1,attribute,[values objectAtIndex:i]);
     sqlite3_bind_int64(update,2,[[keys objectAtIndex:i] longLongValue]);
     if(sqlite3_step(update)!=SQLITE_DONE){
      if(error!=NULL)
       *error=sqliteError(DATABASE,NSPersistentStoreOperationError,[NSString stringWithFormat:@"unable to convert %@",column]);
      sqlite3_finalize(update);
      executeSQL(DATABASE,@"ROLLBACK",NULL);
      return NO;
     }
    }
    sqlite3_finalize(update);
   }

   NSMutableDictionary *metadata=[NSMutableDictionary dictionaryWithDictionary:[self metadata]];

   [metadata setObject:arrays forKey:CDSQLiteArrayColumnsKey];
   [super setMetadata:metadata];
   if(!writeMetadata(DATABASE,metadata,error)){
    executeSQL(DATABASE,@"ROLLBACK",NULL);
    return NO;
   }
   return executeSQL(DATABASE,@"COMMIT",error);
}

/* ------------------------------------------------------------------ */
#pragma mark - Persistent history
/* ------------------------------------------------------------------ */

/* Apple's history lives in ATRANSACTION/ACHANGE (plus a string-interning
   ATRANSACTIONSTRING table); this store uses the same shape under
   Z_-prefixed names, with author/context strings stored inline.  The
   transaction row's Z_PK is the transaction number, which is also what a
   history token records per store. */
-(BOOL)_prepareHistoryTracking:(NSError **)error {
   if(!_historyTracking)
    return YES;

   if(!tableExists(DATABASE,@"Z_ATRANSACTION") &&
      !executeSQL(DATABASE,@"CREATE TABLE Z_ATRANSACTION (Z_PK INTEGER PRIMARY KEY AUTOINCREMENT, ZTIMESTAMP REAL, ZAUTHOR VARCHAR, ZCONTEXTNAME VARCHAR, ZPROCESSID VARCHAR, ZBUNDLEID VARCHAR)",error))
    return NO;

   if(!tableExists(DATABASE,@"Z_ACHANGE") &&
      !executeSQL(DATABASE,@"CREATE TABLE Z_ACHANGE (Z_PK INTEGER PRIMARY KEY AUTOINCREMENT, ZTRANSACTIONID INTEGER, ZCHANGETYPE INTEGER, ZENTITY VARCHAR, ZENTITYPK INTEGER, ZUPDATEDPROPERTIES VARCHAR, ZTOMBSTONE BLOB)",error))
    return NO;

   return YES;
}

-(BOOL)_historyTrackingEnabled {
   return _historyTracking;
}

-(long long)_lastHistoryTransactionNumber {
   if(!_historyTracking || !tableExists(DATABASE,@"Z_ATRANSACTION"))
    return 0;

   sqlite3_stmt *statement=prepareStatement(DATABASE,@"SELECT MAX(Z_PK) FROM Z_ATRANSACTION",NULL);
   long long     result=0;

   if(statement==NULL)
    return 0;

   if(sqlite3_step(statement)==SQLITE_ROW)
    result=sqlite3_column_int64(statement,0);
   sqlite3_finalize(statement);

   return result;
}

/* Opens a transaction row inside the caller's BEGIN/COMMIT and answers
   its number (0 on failure). */
-(long long)_recordHistoryTransactionWithContext:(NSManagedObjectContext *)context error:(NSError **)error {
   sqlite3_stmt *statement=prepareStatement(DATABASE,@"INSERT INTO Z_ATRANSACTION (ZTIMESTAMP, ZAUTHOR, ZCONTEXTNAME, ZPROCESSID, ZBUNDLEID) VALUES (?, ?, ?, ?, ?)",error);

   if(statement==NULL)
    return 0;

   NSString *author=[context transactionAuthor];
   NSString *contextName=[context name];
   NSString *processID=[NSString stringWithFormat:@"%d",(int)[[NSProcessInfo processInfo] processIdentifier]];
   NSString *bundleID=[[NSBundle mainBundle] bundleIdentifier];

   if(bundleID==nil)
    bundleID=[[NSProcessInfo processInfo] processName];

   sqlite3_bind_double(statement,1,[[NSDate date] timeIntervalSinceReferenceDate]);
   if(author!=nil)
    sqlite3_bind_text(statement,2,[author UTF8String],-1,SQLITE_TRANSIENT);
   else
    sqlite3_bind_null(statement,2);
   if(contextName!=nil)
    sqlite3_bind_text(statement,3,[contextName UTF8String],-1,SQLITE_TRANSIENT);
   else
    sqlite3_bind_null(statement,3);
   sqlite3_bind_text(statement,4,[processID UTF8String],-1,SQLITE_TRANSIENT);
   if(bundleID!=nil)
    sqlite3_bind_text(statement,5,[bundleID UTF8String],-1,SQLITE_TRANSIENT);
   else
    sqlite3_bind_null(statement,5);

   BOOL ok=(sqlite3_step(statement)==SQLITE_DONE);

   sqlite3_finalize(statement);

   if(!ok){
    if(error!=NULL)
     *error=sqliteError(DATABASE,NSPersistentStoreSaveError,@"unable to record a history transaction");
    return 0;
   }

   return sqlite3_last_insert_rowid(DATABASE);
}

-(BOOL)_recordHistoryChangeInTransaction:(long long)transactionID
                                    type:(int)changeType
                                  entity:(NSEntityDescription *)entity
                              primaryKey:(long long)primaryKey
                       updatedProperties:(NSString *)updatedProperties
                               tombstone:(NSData *)tombstone
                                   error:(NSError **)error {
   sqlite3_stmt *statement=prepareStatement(DATABASE,@"INSERT INTO Z_ACHANGE (ZTRANSACTIONID, ZCHANGETYPE, ZENTITY, ZENTITYPK, ZUPDATEDPROPERTIES, ZTOMBSTONE) VALUES (?, ?, ?, ?, ?, ?)",error);

   if(statement==NULL)
    return NO;

   sqlite3_bind_int64(statement,1,transactionID);
   sqlite3_bind_int(statement,2,changeType);
   sqlite3_bind_text(statement,3,[[entity name] UTF8String],-1,SQLITE_TRANSIENT);
   sqlite3_bind_int64(statement,4,primaryKey);
   if(updatedProperties!=nil)
    sqlite3_bind_text(statement,5,[updatedProperties UTF8String],-1,SQLITE_TRANSIENT);
   else
    sqlite3_bind_null(statement,5);
   if(tombstone!=nil)
    sqlite3_bind_blob(statement,6,[tombstone bytes],(int)[tombstone length],SQLITE_TRANSIENT);
   else
    sqlite3_bind_null(statement,6);

   BOOL ok=(sqlite3_step(statement)==SQLITE_DONE);

   sqlite3_finalize(statement);

   if(!ok && error!=NULL)
    *error=sqliteError(DATABASE,NSPersistentStoreSaveError,@"unable to record a history change");

   return ok;
}

-(long long)_primaryKeyOfObjectID:(NSManagedObjectID *)objectID {
   return primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID]);
}

/* The source store's history, adopted by this one (just made by
   NSMigrationManager, which recorded its copying as a transaction of
   inserts): what this store recorded is dropped, the source's transactions
   come over under their own numbers - a history token taken from the
   source reads the same here - with each change's entity and key made this
   store's, and a transaction marks the migration, as Apple's does. */
-(BOOL)_adoptHistoryOfStoreAtURL:(NSURL *)sourceURL
                     entityNames:(NSDictionary *)entityNames
                     primaryKeys:(NSDictionary *)primaryKeys
                          author:(NSString *)author
                           error:(NSError **)error {
   if(!_historyTracking)
    return YES;

   NSDictionary        *entities=[[[self persistentStoreCoordinator] managedObjectModel] entitiesByName];
   NSMutableDictionary *orphans=[NSMutableDictionary dictionary];
   BOOL                 attached=NO,ok=NO;

   if(!executeSQL(DATABASE,@"BEGIN",error))
    return NO;

   do {
    if(!executeSQL(DATABASE,@"DELETE FROM Z_ACHANGE",error) ||
       !executeSQL(DATABASE,@"DELETE FROM Z_ATRANSACTION",error))
     break;
    if(tableExists(DATABASE,@"sqlite_sequence") &&
       !executeSQL(DATABASE,@"DELETE FROM sqlite_sequence WHERE name IN ('Z_ATRANSACTION', 'Z_ACHANGE')",error))
     break;

    sqlite3_stmt *attach=prepareStatement(DATABASE,@"ATTACH DATABASE ? AS cd_source",error);

    if(attach==NULL)
     break;
    sqlite3_bind_text(attach,1,[[sourceURL path] UTF8String],-1,SQLITE_TRANSIENT);
    attached=(sqlite3_step(attach)==SQLITE_DONE);
    sqlite3_finalize(attach);
    if(!attached){
     if(error!=NULL)
      *error=sqliteError(DATABASE,NSPersistentStoreOperationError,@"unable to read the migrated store's history");
     break;
    }

    sqlite3_stmt *tables=prepareStatement(DATABASE,@"SELECT COUNT(*) FROM cd_source.sqlite_master WHERE type = 'table' AND name IN ('Z_ATRANSACTION', 'Z_ACHANGE')",error);
    int           found=0;

    if(tables==NULL)
     break;
    if(sqlite3_step(tables)==SQLITE_ROW)
     found=sqlite3_column_int(tables,0);
    sqlite3_finalize(tables);

    if(found==2){
     if(!executeSQL(DATABASE,@"INSERT INTO Z_ATRANSACTION (Z_PK, ZTIMESTAMP, ZAUTHOR, ZCONTEXTNAME, ZPROCESSID, ZBUNDLEID) SELECT Z_PK, ZTIMESTAMP, ZAUTHOR, ZCONTEXTNAME, ZPROCESSID, ZBUNDLEID FROM cd_source.Z_ATRANSACTION",error))
      break;

     sqlite3_stmt *changes=prepareStatement(DATABASE,@"SELECT Z_PK, ZTRANSACTIONID, ZCHANGETYPE, ZENTITY, ZENTITYPK, ZUPDATEDPROPERTIES, ZTOMBSTONE FROM cd_source.Z_ACHANGE ORDER BY Z_PK",error);
     sqlite3_stmt *insert=prepareStatement(DATABASE,@"INSERT INTO Z_ACHANGE (Z_PK, ZTRANSACTIONID, ZCHANGETYPE, ZENTITY, ZENTITYPK, ZUPDATEDPROPERTIES, ZTOMBSTONE) VALUES (?, ?, ?, ?, ?, ?, ?)",error);
     BOOL          failed=(changes==NULL || insert==NULL);

     while(!failed && sqlite3_step(changes)==SQLITE_ROW){
      const char *entityText=(const char *)sqlite3_column_text(changes,3);
      NSString   *sourceName=entityText?[NSString stringWithUTF8String:entityText]:@"";
      NSString   *name=[entityNames objectForKey:sourceName];
      NSEntityDescription *entity=(name!=nil)?[entities objectForKey:name]:nil;

      /* An entity the destination has not: its history goes with it. */
      if(entity==nil)
       continue;

      /* Keyed by the source entity, whose primary-key space this number
         belongs to: two source entities mapped into one destination
         entity both count from 1, and keying by the destination would
         make one's objects the other's. */
      NSNumber *sourceKey=[NSNumber numberWithLongLong:sqlite3_column_int64(changes,4)];
      NSNumber *key=[[primaryKeys objectForKey:sourceName] objectForKey:sourceKey];

      /* An object not migrated (deleted before): a key of its own, never
         one a migrated object has, the same for each of its changes. */
      if(key==nil){
       NSMutableDictionary *mine=[orphans objectForKey:sourceName];

       if(mine==nil){
        mine=[NSMutableDictionary dictionary];
        [orphans setObject:mine forKey:sourceName];
       }
       key=[mine objectForKey:sourceKey];
       if(key==nil){
        long long fresh=[self _nextPrimaryKeyForEntity:entity error:error];

        if(fresh==0){
         failed=YES;
         break;
        }
        key=[NSNumber numberWithLongLong:fresh];
        [mine setObject:key forKey:sourceKey];
       }
      }

      sqlite3_reset(insert);
      sqlite3_clear_bindings(insert);
      sqlite3_bind_int64(insert,1,sqlite3_column_int64(changes,0));
      sqlite3_bind_int64(insert,2,sqlite3_column_int64(changes,1));
      sqlite3_bind_int(insert,3,sqlite3_column_int(changes,2));
      sqlite3_bind_text(insert,4,[name UTF8String],-1,SQLITE_TRANSIENT);
      sqlite3_bind_int64(insert,5,[key longLongValue]);
      if(sqlite3_column_type(changes,5)!=SQLITE_NULL)
       sqlite3_bind_text(insert,6,(const char *)sqlite3_column_text(changes,5),-1,SQLITE_TRANSIENT);
      if(sqlite3_column_type(changes,6)!=SQLITE_NULL)
       sqlite3_bind_blob(insert,7,sqlite3_column_blob(changes,6),sqlite3_column_bytes(changes,6),SQLITE_TRANSIENT);
      if(sqlite3_step(insert)!=SQLITE_DONE){
       if(error!=NULL)
        *error=sqliteError(DATABASE,NSPersistentStoreOperationError,@"unable to carry a history change over");
       failed=YES;
      }
     }
     if(changes!=NULL)
      sqlite3_finalize(changes);
     if(insert!=NULL)
      sqlite3_finalize(insert);
     if(failed)
      break;
    }

    /* The number the migration's own transaction takes, and with it every
       number this store hands out afterwards: above every number the
       source ever gave out, not merely above the rows it still has.  A
       purge leaves the table empty with its numbers spent, and a token
       taken before the purge still names one of them - numbering from 1
       again would put new transactions behind such a token, where nothing
       would ever read them.  (Arbitrated on macOS: a store purged of
       transactions 1 to 3 and then migrated goes on at 4.)

       Given explicitly rather than left to AUTOINCREMENT, whose own
       high-water mark went with the rows deleted above: sqlite_sequence
       has no unique index on name, so it cannot simply be written back -
       INSERT OR REPLACE appends a second row and which one SQLite then
       believes is its business, not ours. */
    long long     markerNumber=1;
    sqlite3_stmt *high=prepareStatement(DATABASE,
        found==2
            ? @"SELECT MAX(COALESCE((SELECT seq FROM cd_source.sqlite_sequence WHERE name = 'Z_ATRANSACTION'), 0),"
               "           COALESCE((SELECT MAX(Z_PK) FROM Z_ATRANSACTION), 0))"
            : @"SELECT COALESCE((SELECT MAX(Z_PK) FROM Z_ATRANSACTION), 0)",error);

    if(high==NULL)
     break;
    if(sqlite3_step(high)==SQLITE_ROW)
     markerNumber=sqlite3_column_int64(high,0)+1;
    sqlite3_finalize(high);

    /* The migration itself: a transaction of its own, with no changes. */
    sqlite3_stmt *marker=prepareStatement(DATABASE,@"INSERT INTO Z_ATRANSACTION (Z_PK, ZTIMESTAMP, ZAUTHOR, ZPROCESSID, ZBUNDLEID) VALUES (?, ?, ?, ?, ?)",error);
    NSString     *processID=[NSString stringWithFormat:@"%d",(int)[[NSProcessInfo processInfo] processIdentifier]];
    NSString     *bundleID=[[NSBundle mainBundle] bundleIdentifier]?:[[NSProcessInfo processInfo] processName];

    if(marker==NULL)
     break;
    sqlite3_bind_int64(marker,1,markerNumber);
    sqlite3_bind_double(marker,2,[[NSDate date] timeIntervalSinceReferenceDate]);
    sqlite3_bind_text(marker,3,[author UTF8String],-1,SQLITE_TRANSIENT);
    sqlite3_bind_text(marker,4,[processID UTF8String],-1,SQLITE_TRANSIENT);
    sqlite3_bind_text(marker,5,[bundleID UTF8String],-1,SQLITE_TRANSIENT);
    ok=(sqlite3_step(marker)==SQLITE_DONE);
    sqlite3_finalize(marker);
    if(!ok && error!=NULL)
     *error=sqliteError(DATABASE,NSPersistentStoreOperationError,@"unable to record the migration in history");
   } while(0);

   if(ok)
    ok=executeSQL(DATABASE,@"COMMIT",error);
   if(!ok)
    executeSQL(DATABASE,@"ROLLBACK",NULL);
   if(attached)
    executeSQL(DATABASE,@"DETACH DATABASE cd_source",NULL);

   return ok;
}

/* The tombstone for a deletion: the last values of the entity's
   attributes marked preservesValueInHistoryOnDeletion, as a binary
   plist keyed by attribute name; nil when the entity flags none. */
/* The attributes whose values a deleted object's history keeps. */
static NSArray *preservedAttributeNames(NSEntityDescription *entity){
   NSMutableArray *names=[NSMutableArray array];
   NSDictionary   *attributes=[entity attributesByName];

   for(NSString *name in attributes)
    if([[attributes objectForKey:name] preservesValueInHistoryOnDeletion])
     [names addObject:name];
   return names;
}

-(NSData *)_tombstoneForEntity:(NSEntityDescription *)entity values:(NSDictionary *)values {
   NSMutableDictionary *tombstone=nil;
   NSDictionary        *attributes=[entity attributesByName];

   for(NSString *name in attributes){
    NSAttributeDescription *attribute=[attributes objectForKey:name];

    if(![attribute preservesValueInHistoryOnDeletion])
     continue;

    id value=[values objectForKey:name];

    if(value==nil || value==[NSNull null])
     continue;
    if(tombstone==nil)
     tombstone=[NSMutableDictionary dictionary];
    [tombstone setObject:value forKey:name];
   }

   if(tombstone==nil)
    return nil;

   return [NSPersistentHistoryChange tombstoneDataWithValues:tombstone];
}

/* Posted after a committed save or batch operation when the store was
   added with NSPersistentStoreRemoteChangeNotificationPostOptionKey.
   The signal itself is contentless, as on Apple; with history tracking
   also on, the userInfo carries the store's new token. */
-(void)_postRemoteChangeNotificationIfEnabled {
   if(!_postsRemoteChangeNotification)
    return;

   NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];

   if(_historyTracking){
    NSDictionary *positions=[NSDictionary dictionaryWithObject:[NSNumber numberWithLongLong:[self _lastHistoryTransactionNumber]] forKey:[self identifier]];
    NSPersistentHistoryToken *token=[[[NSPersistentHistoryToken alloc] _initWithPositions:positions] autorelease];

    [userInfo setObject:token forKey:NSPersistentHistoryTokenKey];
   }
   if([self URL]!=nil)
    [userInfo setObject:[self URL] forKey:@"NSPersistentStoreURL"];

   [[NSNotificationCenter defaultCenter] postNotificationName:NSPersistentStoreRemoteChangeNotification object:[self persistentStoreCoordinator] userInfo:userInfo];
}

/* ------------------------------------------------------------------ */
#pragma mark - Predicate and sort-descriptor translation
/* ------------------------------------------------------------------ */

/* Like Apple's SQLite store, fetch predicates and sort descriptors are
   translated to SQL and evaluated by SQLite whenever possible.  The
   translator is conservative: any construct whose SQL semantics would not
   exactly match in-memory evaluation makes the translation fail, and the
   store falls back to filtering/sorting the fetched objects in memory. */

/* Bound parameters produced by the translator: each entry carries the
   value and the property it is compared against (so attribute values are
   bound with the correct SQLite type). */
static NSDictionary *predicateBinding(NSPropertyDescription *property,id value){
   return [NSDictionary dictionaryWithObjectsAndKeys:value,@"value",property,@"property",nil];
}

static void bindPredicateValue(sqlite3_stmt *statement,int index,NSDictionary *binding){
   NSPropertyDescription *property=[binding objectForKey:@"property"];
   id                     value=[binding objectForKey:@"value"];

   if([property isKindOfClass:[NSAttributeDescription class]])
    bindAttributeValue(statement,index,(NSAttributeDescription *)property,value);
   else /* to-one relationship: value is the destination's Z_PK. */
    sqlite3_bind_int64(statement,index,[value longLongValue]);
}

/* Bound parameters are limited by SQLITE_LIMIT_VARIABLE_NUMBER (999 in
   older SQLite builds); IN collections beyond this size are evaluated in
   memory instead of being batched. */
enum { NSSQLitePersistentStoreMaxInListSize=900 };

/* Attribute types whose stored representation compares exactly like the
   in-memory value.  Decimals are stored as text (lexicographic order) and
   binary/transformable values as non-canonical blobs, so predicates and
   sort descriptors on them are evaluated in memory.  A UUID is stored as
   its 16 bytes, which SQLite orders as -[NSUUID compare:] does. */
static BOOL attributeComparesExactlyInSQL(NSAttributeDescription *attribute){
   switch([attribute attributeType]){
    case NSUUIDAttributeType:
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
    case NSBooleanAttributeType:
    case NSDoubleAttributeType:
    case NSFloatAttributeType:
    case NSDateAttributeType:
    case NSStringAttributeType:
     return YES;
    default:
     return NO;
   }
}

static NSString *escapedLikePattern(NSString *string){
   NSMutableString *result=[NSMutableString stringWithString:string];

   [result replaceOccurrencesOfString:@"\\" withString:@"\\\\" options:0 range:NSMakeRange(0,[result length])];
   [result replaceOccurrencesOfString:@"%" withString:@"\\%" options:0 range:NSMakeRange(0,[result length])];
   [result replaceOccurrencesOfString:@"_" withString:@"\\_" options:0 range:NSMakeRange(0,[result length])];

   return result;
}

static NSString *escapedGlobPattern(NSString *string){
   NSMutableString *result=[NSMutableString stringWithString:string];

   [result replaceOccurrencesOfString:@"[" withString:@"[[]" options:0 range:NSMakeRange(0,[result length])];
   [result replaceOccurrencesOfString:@"*" withString:@"[*]" options:0 range:NSMakeRange(0,[result length])];
   [result replaceOccurrencesOfString:@"?" withString:@"[?]" options:0 range:NSMakeRange(0,[result length])];

   return result;
}

/* Wildcard-match clause: SQLite LIKE is (ASCII) case-insensitive, GLOB is
   case-sensitive, so [c] matches map to LIKE and exact ones to GLOB.
   prefix/suffix are the unescaped wildcards surrounding the constant. */
static NSString *patternMatchClause(NSString *column,NSString *constant,BOOL caseInsensitive,NSString *prefix,NSString *suffix,NSMutableArray *bindings,NSAttributeDescription *attribute){
   NSString *pattern;

   if(caseInsensitive){
    pattern=[NSString stringWithFormat:@"%@%@%@",prefix,escapedLikePattern(constant),suffix];
    [bindings addObject:predicateBinding(attribute,pattern)];
    return [NSString stringWithFormat:@"%@ LIKE ? ESCAPE '\\'",column];
   }

   pattern=[NSString stringWithFormat:@"%@%@%@",[prefix isEqualToString:@"%"]?@"*":@"",escapedGlobPattern(constant),[suffix isEqualToString:@"%"]?@"*":@""];
   [bindings addObject:predicateBinding(attribute,pattern)];
   return [NSString stringWithFormat:@"%@ GLOB ?",column];
}

/* Returns the Z_PK of a to-one relationship constant (an NSManagedObject
   or NSManagedObjectID belonging to this store), or nil when the value
   cannot be resolved to a row of this store. */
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

/* The in-memory fallback filters the context's own objects, so a row named
   in the predicate stands for the context's object for it. */
typedef struct {
   NSPersistentStore      *store;
   NSManagedObjectContext *context;
} CDRowsOfStore;

static id CDContextObjectForObjectID(NSManagedObjectID *objectID,void *info){
   CDRowsOfStore *rows=(CDRowsOfStore *)info;

   if([objectID isTemporaryID] || [objectID persistentStore]!=rows->store)
    return nil;
   return [rows->context objectWithID:objectID];
}

/* Some NSPredicate implementations (e.g. GNUstep base) hand back constant
   values still wrapped in constant NSExpressions; unwrap them. */
static id resolvedConstantValue(id value){
   while([value isKindOfClass:[NSExpression class]] &&
         [(NSExpression *)value expressionType]==NSConstantValueExpressionType)
    value=[(NSExpression *)value constantValue];

   return value;
}

/* The elements of an IN/BETWEEN right-hand side as plain constant values,
   accepting constant collections as well as aggregate expressions.
   Returns nil when any element is not a constant. */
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

/* ------------------------------------------------------------------ */
#pragma mark - Key paths through relationships
/* ------------------------------------------------------------------ */

/* Where a part of a predicate is translated.  The fetched entity's table
   is the query's own and carries no alias: its columns are written bare at
   the top level, and qualified with the table's name inside a subquery -
   where every table is given an alias, so that the name can only mean the
   outer one.  A SUBQUERY's variable, and the rows an ANY walks, are scopes
   of their own, naming the alias of the table their rows are in; key paths
   not through a variable still start from the fetched object, as they do
   when NSPredicate evaluates a SUBQUERY in memory.

   A partial index's predicate is translated with allowsSubqueries off:
   SQLite takes no subquery there. */
typedef struct CDPredicateScope {
   NSEntityDescription           *rootEntity;
   BOOL                           nested;
   BOOL                           allowsSubqueries;
   NSUInteger                    *aliasCount;
   NSString                      *variable;
   NSString                      *alias;
   NSEntityDescription           *entity;
   const struct CDPredicateScope *outer;
} CDPredicateScope;

/* A key path, and where it starts: the fetched object, or the rows of the
   table `alias` names (a SUBQUERY's variable, or the rows an ANY walks). */
typedef struct {
   BOOL                 fromRoot;
   NSString            *alias;
   NSEntityDescription *entity;
   NSArray             *keys;
} CDKeyPath;

/* The rows a to-many key path reaches, as the FROM and WHERE of a subquery
   correlated with the row the key path starts from. */
typedef struct {
   NSString            *from;
   NSString            *where;
   NSString            *alias;
   NSEntityDescription *entity;
   NSString            *ownerKey;     /* the Z_PK of the row owning them */
   BOOL                 throughToOne; /* reached through to-ones first */
} CDToManyRows;

static NSString *qualifiedColumn(NSString *reference,NSString *column){
   if(reference==nil)
    return [NSString stringWithFormat:@"\"%@\"",column];

   return [NSString stringWithFormat:@"%@.\"%@\"",reference,column];
}

static NSString *referenceOfKeyPath(CDKeyPath path,const CDPredicateScope *scope){
   if(!path.fromRoot)
    return path.alias;

   return scope->nested?[NSString stringWithFormat:@"\"%@\"",tableNameForEntity(scope->rootEntity)]:nil;
}

static NSString *nextAlias(const CDPredicateScope *scope){
   (*scope->aliasCount)++;

   return [NSString stringWithFormat:@"t%lu",(unsigned long)*scope->aliasCount];
}

static CDPredicateScope nestedScope(const CDPredicateScope *outer,NSString *variable,NSString *alias,NSEntityDescription *entity){
   CDPredicateScope scope=*outer;

   scope.nested=YES;
   scope.variable=variable;
   scope.alias=alias;
   scope.entity=entity;
   scope.outer=outer;

   return scope;
}

/* The key an argument names: a key path expression, or the constant string
   Apple's parser makes the argument of valueForKeyPath:. */
static NSString *keyOfArgument(NSExpression *argument){
   @try {
    if([argument expressionType]==NSKeyPathExpressionType)
     return [argument keyPath];
    if([argument expressionType]==NSConstantValueExpressionType && [[argument constantValue] isKindOfClass:[NSString class]])
     return [argument constantValue];
   } @catch(NSException *exception){
   }

   return nil;
}

/* Splits an expression reading a key path into what it is read from (nil:
   the evaluated object) and the key path.  $x.name is a valueForKeyPath:
   function over the variable in Apple's Foundation and a key path
   composition - left the variable, right the key path - in gnustep-base;
   SUBQUERY(...).@count reads @count from the subquery the same two ways.
   The parts are asked for by duck typing, so neither framework has to
   publish what the other does not. */
static BOOL splitKeyPathExpression(NSExpression *expression,NSExpression **operand,NSString **keyPath){
   *operand=nil;
   *keyPath=nil;

   @try {
    switch([expression expressionType]){

     case NSKeyPathExpressionType:
      *keyPath=[expression keyPath];
      return (*keyPath!=nil);

     case NSFunctionExpressionType: {
      if(![[expression function] isEqualToString:@"valueForKeyPath:"])
       return NO;

      NSArray *arguments=[expression arguments];

      if([arguments count]!=1)
       return NO;

      *operand=[expression operand];
      *keyPath=keyOfArgument([arguments objectAtIndex:0]);
      return (*operand!=nil && *keyPath!=nil);
     }

     case NSConstantValueExpressionType:
     case NSEvaluatedObjectExpressionType:
     case NSVariableExpressionType:
     case NSUnionSetExpressionType:
     case NSIntersectSetExpressionType:
     case NSMinusSetExpressionType:
     case NSSubqueryExpressionType:
     case NSAggregateExpressionType:
      return NO;

     default: {
      NSExpression *left=[expression leftExpression];
      NSExpression *right=[expression rightExpression];

      if(left==nil || right==nil || [right expressionType]!=NSKeyPathExpressionType)
       return NO;

      *operand=left;
      *keyPath=[right keyPath];
      return (*keyPath!=nil);
     }
    }
   } @catch(NSException *exception){
    return NO;
   }
}

/* Where a key path read from operand starts: the evaluated object - the
   fetched one, inside a SUBQUERY too - or a variable a SUBQUERY around it
   binds.  NO for anything else. */
static BOOL resolveKeyPath(const CDPredicateScope *scope,NSExpression *operand,NSString *keyPath,CDKeyPath *path){
   NSArray *keys=[keyPath componentsSeparatedByString:@"."];

   for(NSString *key in keys)
    if([key length]==0)
     return NO;

   path->keys=keys;

   if(operand==nil || [operand expressionType]==NSEvaluatedObjectExpressionType){
    path->fromRoot=YES;
    path->alias=nil;
    path->entity=scope->rootEntity;
    return YES;
   }

   if([operand expressionType]!=NSVariableExpressionType)
    return NO;

   for(const CDPredicateScope *check=scope;check!=NULL;check=check->outer)
    if(check->variable!=nil && [check->variable isEqualToString:[operand variable]]){
     path->fromRoot=NO;
     path->alias=check->alias;
     path->entity=check->entity;
     return YES;
    }

   return NO;
}

static BOOL resolveKeyPathExpression(const CDPredicateScope *scope,NSExpression *expression,CDKeyPath *path){
   NSExpression *operand=nil;
   NSString     *keyPath=nil;

   if(!splitKeyPathExpression(expression,&operand,&keyPath))
    return NO;

   return resolveKeyPath(scope,operand,keyPath,path);
}

/* The Z_PK of the row a chain of to-one keys reaches from reference - NULL
   where one of them is not set - and the entity it is of; nil when a key
   is not a to-one relationship.  The first key is a column of the
   reference's own row, each further one a lookup by primary key. */
-(NSString *)_primaryKeyReachedFrom:(NSString *)reference entity:(NSEntityDescription *)entity keys:(NSArray *)keys scope:(const CDPredicateScope *)scope reached:(NSEntityDescription **)reached {
   NSString            *key=qualifiedColumn(reference,@"Z_PK");
   NSEntityDescription *current=entity;
   NSUInteger           index=0;

   for(NSString *name in keys){
    NSRelationshipDescription *relationship=[propertiesForEntityChain(current) objectForKey:name];

    if(![relationship isKindOfClass:[NSRelationshipDescription class]] || [relationship isToMany] || [relationship destinationEntity]==nil)
     return nil;

    if(index==0)
     key=qualifiedColumn(reference,columnOf(current,name));
    else {
     if(!scope->allowsSubqueries)
      return nil;

     NSString *alias=nextAlias(scope);

     key=[NSString stringWithFormat:@"(SELECT %@ FROM \"%@\" AS %@ WHERE %@ = %@)",qualifiedColumn(alias,columnOf(current,name)),tableNameForEntity(current),alias,qualifiedColumn(alias,@"Z_PK"),key];
    }

    current=[relationship destinationEntity];
    index++;
   }

   *reached=current;
   return key;
}

/* The SQL value of a key path naming an attribute or a to-one relationship
   through to-ones only: a column, or a lookup that is NULL when a to-one on
   the way is not set, as the key path's value is nil then. */
-(NSString *)_columnForKeyPath:(CDKeyPath)path scope:(const CDPredicateScope *)scope property:(NSPropertyDescription **)property {
   NSString            *reference=referenceOfKeyPath(path,scope);
   NSUInteger           count=[path.keys count];
   NSEntityDescription *owner=path.entity;
   NSString            *ownerKey=nil;
   NSUInteger           hops;
   NSString            *name;

   if(count==0)
    return nil;

   /* The to-ones the key path goes through, and what it names at their
      end: a property, or an element of a composite by its key path from
      the object ("location.latitude"). */
   hops=count-1;
   name=[path.keys lastObject];
   {
    NSEntityDescription *at=path.entity;
    NSUInteger           i;

    for(i=0;i+1<count;i++){
     NSPropertyDescription *step=[propertiesForEntityChain(at) objectForKey:[path.keys objectAtIndex:i]];

     if([step isKindOfClass:[NSCompositeAttributeDescription class]]){
      hops=i;
      name=[[path.keys subarrayWithRange:NSMakeRange(i,count-i)] componentsJoinedByString:@"."];
      break;
     }
     if(![step isKindOfClass:[NSRelationshipDescription class]] || [(NSRelationshipDescription *)step isToMany] ||
        [(NSRelationshipDescription *)step destinationEntity]==nil)
      break;
     at=[(NSRelationshipDescription *)step destinationEntity];
    }
   }

   if(hops>0){
    if(!scope->allowsSubqueries)
     return nil;

    /* The owner's key is read inside the lookup, so the fetched table's
       columns are qualified: bare, a foreign key would name the lookup's
       own column when its table has one of that name - always, when a
       to-one leads back to the same entity (parent.name). */
    CDPredicateScope inner=nestedScope(scope,nil,nil,nil);

    ownerKey=[self _primaryKeyReachedFrom:referenceOfKeyPath(path,&inner) entity:path.entity keys:[path.keys subarrayWithRange:NSMakeRange(0,hops)] scope:scope reached:&owner];

    if(ownerKey==nil)
     return nil;
   }

   /* A composite itself has no column: compared whole, it is evaluated in
      memory. */
   NSPropertyDescription *leaf=[columnPropertiesForEntityChain(owner) objectForKey:name];

   if([leaf isKindOfClass:[NSRelationshipDescription class]]){
    if([(NSRelationshipDescription *)leaf isToMany])
     return nil;
   }
   else if(![leaf isKindOfClass:[NSAttributeDescription class]])
    return nil;

   *property=leaf;

   if(hops==0)
    return qualifiedColumn(reference,columnOf(owner,name));

   NSString *alias=nextAlias(scope);

   return [NSString stringWithFormat:@"(SELECT %@ FROM \"%@\" AS %@ WHERE %@ = %@)",qualifiedColumn(alias,columnOf(owner,name)),tableNameForEntity(owner),alias,qualifiedColumn(alias,@"Z_PK"),ownerKey];
}

/* The rows a key path of to-ones ending in a to-many reaches: those of the
   destination table whose foreign key names the owner, or, for a
   many-to-many or inverse-less to-many, those its join table pairs with
   the owner. */
-(BOOL)_toManyRows:(CDToManyRows *)rows keyPath:(CDKeyPath)path scope:(const CDPredicateScope *)scope {
   NSUInteger count=[path.keys count];

   if(!scope->allowsSubqueries || count==0)
    return NO;

   /* The owner's key is only ever read inside the subquery (or beside it,
      at the same level), so the fetched table's columns are qualified. */
   CDPredicateScope     inner=nestedScope(scope,nil,nil,nil);
   NSEntityDescription *owner=nil;
   NSString            *ownerKey=[self _primaryKeyReachedFrom:referenceOfKeyPath(path,&inner) entity:path.entity keys:[path.keys subarrayWithRange:NSMakeRange(0,count-1)] scope:&inner reached:&owner];

   if(ownerKey==nil)
    return NO;

   NSRelationshipDescription *relationship=[propertiesForEntityChain(owner) objectForKey:[path.keys lastObject]];

   if(![relationship isKindOfClass:[NSRelationshipDescription class]] || ![relationship isToMany])
    return NO;

   NSEntityDescription *destination=[relationship destinationEntity];

   if(destination==nil || [_entityIDs objectForKey:[destination name]]==nil || [_entityIDs objectForKey:[[relationship entity] name]]==nil)
    return NO;

   NSString       *alias=nextAlias(scope);
   NSString       *table=tableNameForEntity(destination);
   NSMutableArray *conditions=[NSMutableArray array];

   if(relationshipUsesJoinTable(relationship)){
    NSDictionary *join=[self _joinSpecForRelationship:relationship];
    NSString     *joinAlias=nextAlias(scope);

    rows->from=[NSString stringWithFormat:@"\"%@\" AS %@ JOIN \"%@\" AS %@ ON %@ = %@",[join objectForKey:@"table"],joinAlias,table,alias,qualifiedColumn(alias,@"Z_PK"),qualifiedColumn(joinAlias,[join objectForKey:@"destinationColumn"])];
    [conditions addObject:[NSString stringWithFormat:@"%@ = %@",qualifiedColumn(joinAlias,[join objectForKey:@"ownerColumn"]),ownerKey]];
   }
   else {
    rows->from=[NSString stringWithFormat:@"\"%@\" AS %@",table,alias];
    [conditions addObject:[NSString stringWithFormat:@"%@ = %@",qualifiedColumn(alias,columnOfProperty([relationship inverseRelationship])),ownerKey]];
   }

   /* Entities sharing the destination's table may have a column of the
      same name; only the destination's own rows are its members. */
   rows->where=[[conditions componentsJoinedByString:@" AND "] stringByAppendingString:[self _onlyRowsOfEntity:destination column:qualifiedColumn(alias,@"Z_ENT")]];
   rows->alias=alias;
   rows->entity=destination;
   rows->ownerKey=ownerKey;
   rows->throughToOne=(count>1);

   return YES;
}

/* Attribute types that compare with one another in SQL as they do in
   memory: numbers with numbers, strings with strings, dates with dates. */
static int attributeComparisonFamily(NSPropertyDescription *property){
   if(![property isKindOfClass:[NSAttributeDescription class]] || attributeStoresExternally(property) || !attributeComparesExactlyInSQL((NSAttributeDescription *)property))
    return 0;

   switch([(NSAttributeDescription *)property attributeType]){
    case NSStringAttributeType: return 2;
    case NSDateAttributeType:   return 3;
    case NSUUIDAttributeType:   return 4;
    default:                    return 1;
   }
}

/* One key path's value compared with another's, as `$x.odometer <
   odometer`.  NULL compares as SQL has it - false - which is what Apple's
   store answers, as it does for a constant. */
static NSString *columnComparisonClause(NSString *left,NSPropertyDescription *leftProperty,NSString *right,NSPropertyDescription *rightProperty,NSPredicateOperatorType operator,NSComparisonPredicateOptions options){
   int family=attributeComparisonFamily(leftProperty);

   if(options!=0 || family==0 || family!=attributeComparisonFamily(rightProperty))
    return nil;

   NSString *operatorSQL;

   switch(operator){
    case NSEqualToPredicateOperatorType:              operatorSQL=@"="; break;
    case NSNotEqualToPredicateOperatorType:           operatorSQL=@"<>"; break;
    case NSLessThanPredicateOperatorType:             operatorSQL=@"<"; break;
    case NSLessThanOrEqualToPredicateOperatorType:    operatorSQL=@"<="; break;
    case NSGreaterThanPredicateOperatorType:          operatorSQL=@">"; break;
    case NSGreaterThanOrEqualToPredicateOperatorType: operatorSQL=@">="; break;
    default:                                          return nil;
   }

   return [NSString stringWithFormat:@"%@ %@ %@",left,operatorSQL,right];
}

/* ------------------------------------------------------------------ */
#pragma mark - Comparisons
/* ------------------------------------------------------------------ */

/* A value - a column, or a lookup through to-ones - compared with the
   right-hand side: a constant, a constant collection (IN, BETWEEN), or
   another key path. */
-(NSString *)_clauseForColumn:(NSString *)column property:(NSPropertyDescription *)property operator:(NSPredicateOperatorType)operator options:(NSComparisonPredicateOptions)options rhs:(NSExpression *)rhs scope:(const CDPredicateScope *)scope bindings:(NSMutableArray *)bindings {
   BOOL caseInsensitive=(options&NSCaseInsensitivePredicateOption)!=0;
   BOOL rhsIsCollection=(operator==NSInPredicateOperatorType || operator==NSBetweenPredicateOperatorType);

   if(!rhsIsCollection && [rhs expressionType]!=NSConstantValueExpressionType){
    CDKeyPath              other;
    NSPropertyDescription *otherProperty=nil;

    if(!resolveKeyPathExpression(scope,rhs,&other))
     return nil;

    NSString *otherColumn=[self _columnForKeyPath:other scope:scope property:&otherProperty];

    if(otherColumn==nil)
     return nil;

    return columnComparisonClause(column,property,otherColumn,otherProperty,operator,options);
   }

   id constant=rhsIsCollection?nil:resolvedConstantValue([rhs constantValue]);

   if(constant==[NSNull null])
    constant=nil;
   if([constant isKindOfClass:[NSExpression class]])
    return nil;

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

    [bindings addObject:predicateBinding(relationship,primaryKey)];
    return [NSString stringWithFormat:@"%@ %@ ?",column,(operator==NSEqualToPredicateOperatorType)?@"=":@"<>"];
   }

   if(![property isKindOfClass:[NSAttributeDescription class]])
    return nil;

   /* An external value's column holds a marker and the bytes, or a file's
      name: only whether there is a value at all is a question for SQL. */
   if(attributeStoresExternally(property)){
    if(constant!=nil || rhsIsCollection || (operator!=NSEqualToPredicateOperatorType && operator!=NSNotEqualToPredicateOperatorType))
     return nil;
    return [NSString stringWithFormat:@"%@ IS %@NULL",column,(operator==NSEqualToPredicateOperatorType)?@"":@"NOT "];
   }

   NSAttributeDescription *attribute=(NSAttributeDescription *)property;

   if(!attributeComparesExactlyInSQL(attribute))
    return nil;

   /* A UUID column is compared with UUIDs only. */
   if([attribute attributeType]==NSUUIDAttributeType){
    NSArray *values=rhsIsCollection?constantCollectionFromExpression(rhs):(constant!=nil?[NSArray arrayWithObject:constant]:[NSArray array]);

    if(values==nil || caseInsensitive)
     return nil;
    for(id value in values)
     if(![value isKindOfClass:[NSUUID class]])
      return nil;
   }

   /* String matching against attributes stored as text only. */
   switch(operator){
    case NSLikePredicateOperatorType:
    case NSBeginsWithPredicateOperatorType:
    case NSEndsWithPredicateOperatorType:
    case NSContainsPredicateOperatorType:
     if([attribute attributeType]!=NSStringAttributeType || ![constant isKindOfClass:[NSString class]])
      return nil;
     break;
    default:
     break;
   }

   NSString *collate=caseInsensitive?@" COLLATE NOCASE":@"";

   switch(operator){

    case NSEqualToPredicateOperatorType:
     if(constant==nil)
      return [NSString stringWithFormat:@"%@ IS NULL",column];
     [bindings addObject:predicateBinding(attribute,constant)];
     return [NSString stringWithFormat:@"%@ = ?%@",column,collate];

    case NSNotEqualToPredicateOperatorType:
     if(constant==nil)
      return [NSString stringWithFormat:@"%@ IS NOT NULL",column];
     /* Like Apple's SQLite store, NULL rows do not match a != constant
        comparison (SQL NULL semantics). */
     [bindings addObject:predicateBinding(attribute,constant)];
     return [NSString stringWithFormat:@"%@ <> ?%@",column,collate];

    case NSLessThanPredicateOperatorType:
    case NSLessThanOrEqualToPredicateOperatorType:
    case NSGreaterThanPredicateOperatorType:
    case NSGreaterThanOrEqualToPredicateOperatorType: {
     if(constant==nil || caseInsensitive)
      return nil;

     NSString *operatorSQL=(operator==NSLessThanPredicateOperatorType)?@"<":
                           (operator==NSLessThanOrEqualToPredicateOperatorType)?@"<=":
                           (operator==NSGreaterThanPredicateOperatorType)?@">":@">=";

     [bindings addObject:predicateBinding(attribute,constant)];
     return [NSString stringWithFormat:@"%@ %@ ?",column,operatorSQL];
    }

    case NSInPredicateOperatorType: {
     if(caseInsensitive)
      return nil;

     NSArray *elements=constantCollectionFromExpression(rhs);

     if(elements==nil)
      return nil;

     NSUInteger count=[elements count];

     if(count==0)
      return @"0";
     if(count>NSSQLitePersistentStoreMaxInListSize)
      return nil;

     NSMutableArray *placeholders=[NSMutableArray array];

     for(id element in elements){
      [bindings addObject:predicateBinding(attribute,element)];
      [placeholders addObject:@"?"];
     }

     return [NSString stringWithFormat:@"%@ IN (%@)",column,[placeholders componentsJoinedByString:@", "]];
    }

    case NSBetweenPredicateOperatorType: {
     if(caseInsensitive)
      return nil;

     NSArray *elements=constantCollectionFromExpression(rhs);

     if([elements count]!=2)
      return nil;

     [bindings addObject:predicateBinding(attribute,[elements objectAtIndex:0])];
     [bindings addObject:predicateBinding(attribute,[elements objectAtIndex:1])];
     return [NSString stringWithFormat:@"%@ BETWEEN ? AND ?",column];
    }

    case NSBeginsWithPredicateOperatorType:
     return patternMatchClause(column,constant,caseInsensitive,@"",@"%",bindings,attribute);

    case NSEndsWithPredicateOperatorType:
     return patternMatchClause(column,constant,caseInsensitive,@"%",@"",bindings,attribute);

    case NSContainsPredicateOperatorType:
     return patternMatchClause(column,constant,caseInsensitive,@"%",@"%",bindings,attribute);

    case NSLikePredicateOperatorType: {
     /* NSPredicate LIKE wildcards: * (any sequence) and ? (any single
        character). */
     if(caseInsensitive){
      NSMutableString *pattern=[NSMutableString stringWithString:escapedLikePattern(constant)];

      [pattern replaceOccurrencesOfString:@"*" withString:@"%" options:0 range:NSMakeRange(0,[pattern length])];
      [pattern replaceOccurrencesOfString:@"?" withString:@"_" options:0 range:NSMakeRange(0,[pattern length])];
      [bindings addObject:predicateBinding(attribute,pattern)];
      return [NSString stringWithFormat:@"%@ LIKE ? ESCAPE '\\'",column];
     }

     NSMutableString *pattern=[NSMutableString stringWithString:constant];

     [pattern replaceOccurrencesOfString:@"[" withString:@"[[]" options:0 range:NSMakeRange(0,[pattern length])];
     [bindings addObject:predicateBinding(attribute,pattern)];
     return [NSString stringWithFormat:@"%@ GLOB ?",column];
    }

    default:
     return nil;
   }
}

/* ------------------------------------------------------------------ */
#pragma mark - Asking inside an array of values
/* ------------------------------------------------------------------ */

/* Whether this SQLite has its JSON functions: built in from 3.38, and in
   most builds before.  Without them, predicates over arrays of values are
   evaluated in memory. */
static BOOL sqliteHasJSON(sqlite3 *database){
   static int hasJSON=-1;

   if(hasJSON<0){
    sqlite3_stmt *statement=prepareStatement(database,@"SELECT json_array_length('[]')",NULL);

    hasJSON=(statement!=NULL);
    if(statement!=NULL)
     sqlite3_finalize(statement);
   }
   return hasJSON;
}

/* An element's value in json_each's row.  A number of a Double, Float or
   Date array is kept as a string where it is NaN or infinite, and a string
   compares with no number as it would in memory, so it is NULL here. */
static NSString *elementValueSQL(NSString *alias,NSAttributeType elementType){
   switch(elementType){
    case NSDoubleAttributeType:
    case NSFloatAttributeType:
    case NSDateAttributeType:
     return [NSString stringWithFormat:@"(CASE WHEN %@.type IN ('real', 'integer') THEN %@.value END)",alias,alias];
    default:
     return [NSString stringWithFormat:@"%@.value",alias];
   }
}

/* The column of an array attribute a key path of one key names, from the
   row it starts at, and the array's element type; nil for any other key
   path. */
-(NSString *)_arrayColumnForKeyPath:(CDKeyPath)path scope:(const CDPredicateScope *)scope elementType:(NSAttributeType *)elementType {
   if([path.keys count]!=1 || !scope->allowsSubqueries || !sqliteHasJSON(DATABASE))
    return nil;

   NSPropertyDescription *property=[propertiesForEntityChain(path.entity) objectForKey:[path.keys objectAtIndex:0]];
   NSAttributeType        type=arrayElementType(property);

   if(type==NSUndefinedAttributeType)
    return nil;

   /* Read inside a subquery over the elements, so qualified. */
   CDPredicateScope inner=nestedScope(scope,nil,nil,nil);

   *elementType=type;
   return qualifiedColumn(referenceOfKeyPath(path,&inner),columnOf(path.entity,[property name]));
}

/* One element compared with a constant, as a column of its type would be,
   with what NSPredicate means for an element: != holds for a null element,
   and a comparison with nil is left to memory, where the frameworks do not
   agree on it.  A decimal is kept as text, which orders as no decimal
   does; a UUID as its uppercase string, which orders as its bytes. */
-(NSString *)_clauseForElement:(NSString *)value elementType:(NSAttributeType)elementType operator:(NSPredicateOperatorType)operator options:(NSComparisonPredicateOptions)options rhs:(NSExpression *)rhs scope:(const CDPredicateScope *)scope bindings:(NSMutableArray *)bindings {
   BOOL rhsIsCollection=(operator==NSInPredicateOperatorType || operator==NSBetweenPredicateOperatorType);

   if(elementType==NSDecimalAttributeType)
    return nil;

   if(!rhsIsCollection){
    if([rhs expressionType]!=NSConstantValueExpressionType)
     return nil;

    id constant=resolvedConstantValue([rhs constantValue]);

    if(constant==nil || constant==[NSNull null])
     return nil;
   }

   NSAttributeType comparedType=elementType;

   if(elementType==NSUUIDAttributeType){
    NSArray        *values=rhsIsCollection?constantCollectionFromExpression(rhs):[NSArray arrayWithObject:resolvedConstantValue([rhs constantValue])];
    NSMutableArray *strings=[NSMutableArray array];

    if(values==nil || options!=0)
     return nil;
    switch(operator){
     case NSLikePredicateOperatorType:
     case NSBeginsWithPredicateOperatorType:
     case NSEndsWithPredicateOperatorType:
     case NSContainsPredicateOperatorType:
     case NSMatchesPredicateOperatorType:
      return nil;
     default:
      break;
    }
    for(id uuid in values){
     if(![uuid isKindOfClass:[NSUUID class]])
      return nil;
     [strings addObject:[(NSUUID *)uuid UUIDString]];
    }
    rhs=[NSExpression expressionForConstantValue:rhsIsCollection?(id)strings:(id)[strings objectAtIndex:0]];
    comparedType=NSStringAttributeType;
   }

   NSString *clause=[self _clauseForColumn:value property:elementAttribute(comparedType) operator:operator options:options rhs:rhs scope:scope bindings:bindings];

   if(clause!=nil && operator==NSNotEqualToPredicateOperatorType)
    clause=[NSString stringWithFormat:@"(%@ IS NULL OR %@)",value,clause];

   return clause;
}

/* ANY or ALL of an array's elements against a constant.  ALL is "none
   fails it", which holds for an empty array and for none at all, as it
   does in memory. */
-(NSString *)_clauseForArrayColumn:(NSString *)column elementType:(NSAttributeType)elementType modifier:(NSComparisonPredicateModifier)modifier operator:(NSPredicateOperatorType)operator options:(NSComparisonPredicateOptions)options rhs:(NSExpression *)rhs scope:(const CDPredicateScope *)scope bindings:(NSMutableArray *)bindings {
   NSString *alias=nextAlias(scope);
   NSString *clause=[self _clauseForElement:elementValueSQL(alias,elementType) elementType:elementType operator:operator options:options rhs:rhs scope:scope bindings:bindings];

   if(clause==nil)
    return nil;

   if(modifier==NSAllPredicateModifier)
    return [NSString stringWithFormat:@"NOT EXISTS (SELECT 1 FROM json_each(%@) AS %@ WHERE (%@) IS NOT TRUE)",column,alias,clause];

   return [NSString stringWithFormat:@"EXISTS (SELECT 1 FROM json_each(%@) AS %@ WHERE %@)",column,alias,clause];
}

/* The predicate of SUBQUERY(tags, $t, ...) over an array, against its
   element: $t itself, compared with constants. */
-(NSString *)_translateElementPredicate:(NSPredicate *)predicate variable:(NSString *)variable elementType:(NSAttributeType)elementType value:(NSString *)value scope:(const CDPredicateScope *)scope bindings:(NSMutableArray *)bindings {
   if([predicate isKindOfClass:[NSCompoundPredicate class]]){
    NSCompoundPredicate *compound=(NSCompoundPredicate *)predicate;
    NSMutableArray      *clauses=[NSMutableArray array];

    for(NSPredicate *subpredicate in [compound subpredicates]){
     NSString *clause=[self _translateElementPredicate:subpredicate variable:variable elementType:elementType value:value scope:scope bindings:bindings];

     if(clause==nil)
      return nil;
     [clauses addObject:clause];
    }

    switch([compound compoundPredicateType]){
     case NSNotPredicateType:
      return ([clauses count]==1)?[NSString stringWithFormat:@"NOT (%@)",[clauses objectAtIndex:0]]:nil;
     case NSAndPredicateType:
      return ([clauses count]==0)?@"1":[NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" AND "]];
     case NSOrPredicateType:
      return ([clauses count]==0)?@"0":[NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" OR "]];
     default:
      return nil;
    }
   }

   if(![predicate isKindOfClass:[NSComparisonPredicate class]])
    return nil;

   NSComparisonPredicate  *comparison=(NSComparisonPredicate *)predicate;
   NSExpression           *lhs=[comparison leftExpression];
   NSExpression           *rhs=[comparison rightExpression];
   NSPredicateOperatorType operator=[comparison predicateOperatorType];

   if([comparison comparisonPredicateModifier]!=NSDirectPredicateModifier || ([comparison options]&~NSCaseInsensitivePredicateOption)!=0)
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

   return [self _clauseForElement:value elementType:elementType operator:operator options:[comparison options] rhs:rhs scope:scope bindings:bindings];
}

/* ANY toMany.key <op> <value>: some member's value matches - an EXISTS
   over the members.  The key path may reach the to-many through to-ones
   first and go on through to-ones after it; a second to-many is left to
   the in-memory fallback, as Apple's store refuses it.  So is a nil
   constant: in memory ANY skips the nils a to-many's values hold, while
   SQL would find them. */
-(NSString *)_translateAnyComparisonOfKeyPath:(CDKeyPath)path operator:(NSPredicateOperatorType)operator options:(NSComparisonPredicateOptions)options rhs:(NSExpression *)rhs scope:(const CDPredicateScope *)scope bindings:(NSMutableArray *)bindings {
   NSEntityDescription *current=path.entity;
   NSUInteger           count=[path.keys count];
   NSUInteger           toManyIndex=NSNotFound;

   for(NSUInteger index=0;index<count && toManyIndex==NSNotFound;index++){
    NSRelationshipDescription *relationship=[propertiesForEntityChain(current) objectForKey:[path.keys objectAtIndex:index]];

    if(![relationship isKindOfClass:[NSRelationshipDescription class]])
     return nil;
    if([relationship isToMany])
     toManyIndex=index;
    else
     current=[relationship destinationEntity];
   }

   if(toManyIndex==NSNotFound || toManyIndex+1>=count)
    return nil;

   if(operator!=NSInPredicateOperatorType && operator!=NSBetweenPredicateOperatorType &&
      [rhs expressionType]==NSConstantValueExpressionType){
    id constant=resolvedConstantValue([rhs constantValue]);

    if(constant==nil || constant==[NSNull null])
     return nil;
   }

   CDKeyPath    collection=path;
   CDToManyRows rows;

   collection.keys=[path.keys subarrayWithRange:NSMakeRange(0,toManyIndex+1)];

   if(![self _toManyRows:&rows keyPath:collection scope:scope])
    return nil;

   CDPredicateScope       inner=nestedScope(scope,nil,rows.alias,rows.entity);
   CDKeyPath              member={NO,rows.alias,rows.entity,[path.keys subarrayWithRange:NSMakeRange(toManyIndex+1,count-toManyIndex-1)]};
   NSPropertyDescription *property=nil;
   NSString              *column=[self _columnForKeyPath:member scope:&inner property:&property];

   if(column==nil)
    return nil;

   NSString *clause=[self _clauseForColumn:column property:property operator:operator options:options rhs:rhs scope:&inner bindings:bindings];

   if(clause==nil)
    return nil;

   return [NSString stringWithFormat:@"EXISTS (SELECT 1 FROM %@ WHERE %@ AND %@)",rows.from,rows.where,clause];
}

/* What an expression counts, when it counts a to-many: the key path of
   toMany.@count and count:(toMany), or the collection, variable and
   predicate of SUBQUERY(...).@count and count:(SUBQUERY(...)) - the last
   is how ODataKit writes an OData any() or all().  NO when the expression
   counts nothing. */
static BOOL countedCollection(NSExpression *expression,NSExpression **operand,NSString **keyPath,NSString **variable,NSPredicate **predicate){
   NSExpression *subquery=nil;

   *operand=nil;
   *keyPath=nil;
   *variable=nil;
   *predicate=nil;

   @try {
    if([expression expressionType]==NSFunctionExpressionType && [[expression function] isEqualToString:@"count:"]){
     NSArray *arguments=[expression arguments];

     if([arguments count]!=1)
      return NO;

     NSExpression *argument=[arguments objectAtIndex:0];

     if([argument expressionType]==NSSubqueryExpressionType)
      subquery=argument;
     else if(!splitKeyPathExpression(argument,operand,keyPath))
      return NO;
    }
    else {
     NSExpression *source=nil;
     NSString     *path=nil;

     if(!splitKeyPathExpression(expression,&source,&path))
      return NO;

     if([path isEqualToString:@"@count"]){
      if([source expressionType]!=NSSubqueryExpressionType)
       return NO;
      subquery=source;
     }
     else if([path hasSuffix:@".@count"]){
      *operand=source;
      *keyPath=[path substringToIndex:[path length]-[@".@count" length]];
     }
     else
      return NO;
    }

    if(subquery!=nil){
     id collection=[subquery collection];

     if(![collection isKindOfClass:[NSExpression class]] || !splitKeyPathExpression(collection,operand,keyPath))
      return NO;

     *variable=[subquery variable];
     *predicate=[subquery predicate];

     if(*variable==nil)
      return NO;
    }
   } @catch(NSException *exception){
    return NO;
   }

   return (*keyPath!=nil);
}

/* A count of a to-many's members - all of them, or those a SUBQUERY's
   predicate holds for - compared with a whole number.  Compared with
   nought, it is whether there is one (EXISTS); otherwise a correlated
   COUNT(*).

   Reached through a to-one that is not set, the count is nil in memory,
   and nil is equal to, less and greater than no number, but unequal to
   every one; that is said in SQL as well. */
-(NSString *)_translateCountOf:(NSExpression *)lhs operator:(NSPredicateOperatorType)operator options:(NSComparisonPredicateOptions)options rhs:(NSExpression *)rhs scope:(const CDPredicateScope *)scope bindings:(NSMutableArray *)bindings isCount:(BOOL *)isCount {
   NSExpression *operand=nil;
   NSString     *keyPath=nil;
   NSString     *variable=nil;
   NSPredicate  *predicate=nil;

   *isCount=countedCollection(lhs,&operand,&keyPath,&variable,&predicate);

   if(!*isCount)
    return nil;

   if(options!=0 || [rhs expressionType]!=NSConstantValueExpressionType)
    return nil;

   id number=resolvedConstantValue([rhs constantValue]);

   if(![number isKindOfClass:[NSNumber class]] || [number doubleValue]!=(double)[number longLongValue])
    return nil;

   long long count=[number longLongValue];
   NSString *operatorSQL;

   switch(operator){
    case NSEqualToPredicateOperatorType:              operatorSQL=@"="; break;
    case NSNotEqualToPredicateOperatorType:           operatorSQL=@"<>"; break;
    case NSLessThanPredicateOperatorType:             operatorSQL=@"<"; break;
    case NSLessThanOrEqualToPredicateOperatorType:    operatorSQL=@"<="; break;
    case NSGreaterThanPredicateOperatorType:          operatorSQL=@">"; break;
    case NSGreaterThanOrEqualToPredicateOperatorType: operatorSQL=@">="; break;
    default:                                          return nil;
   }

   CDKeyPath    collection;
   CDToManyRows rows;

   if(!resolveKeyPath(scope,operand,keyPath,&collection))
    return nil;

   /* An array of values counts its elements - nil when it has none at
      all, which only != holds for. */
   NSAttributeType elementType=NSUndefinedAttributeType;
   NSString       *arrayColumn=[self _arrayColumnForKeyPath:collection scope:scope elementType:&elementType];

   if(arrayColumn!=nil){
    NSString *countSQL=[NSString stringWithFormat:@"json_array_length(%@)",arrayColumn];

    if(predicate!=nil){
     NSString *alias=nextAlias(scope);
     NSString *clause=[self _translateElementPredicate:predicate variable:variable elementType:elementType value:elementValueSQL(alias,elementType) scope:scope bindings:bindings];

     if(clause==nil)
      return nil;
     countSQL=[NSString stringWithFormat:@"(CASE WHEN %@ IS NULL THEN NULL ELSE (SELECT COUNT(*) FROM json_each(%@) AS %@ WHERE %@) END)",arrayColumn,arrayColumn,alias,clause];
    }

    if(operator==NSNotEqualToPredicateOperatorType)
     return [NSString stringWithFormat:@"COALESCE(%@ <> %lld, 1)",countSQL,count];
    return [NSString stringWithFormat:@"%@ %@ %lld",countSQL,operatorSQL,count];
   }

   if(![self _toManyRows:&rows keyPath:collection scope:scope])
    return nil;

   NSString *where=rows.where;

   if(predicate!=nil){
    CDPredicateScope inner=nestedScope(scope,variable,rows.alias,rows.entity);
    NSString        *clause=[self _translatePredicate:predicate scope:&inner bindings:bindings];

    if(clause==nil)
     return nil;

    where=[NSString stringWithFormat:@"%@ AND (%@)",where,clause];
   }

   BOOL     some=((operator==NSGreaterThanPredicateOperatorType && count==0) ||
                  (operator==NSGreaterThanOrEqualToPredicateOperatorType && count==1) ||
                  (operator==NSNotEqualToPredicateOperatorType && count==0));
   BOOL     none=((operator==NSEqualToPredicateOperatorType && count==0) ||
                  (operator==NSLessThanPredicateOperatorType && count==1) ||
                  (operator==NSLessThanOrEqualToPredicateOperatorType && count==0));
   NSString *clause;

   if(some || none)
    clause=[NSString stringWithFormat:@"%@EXISTS (SELECT 1 FROM %@ WHERE %@)",none?@"NOT ":@"",rows.from,where];
   else
    clause=[NSString stringWithFormat:@"(SELECT COUNT(*) FROM %@ WHERE %@) %@ %lld",rows.from,where,operatorSQL,count];

   if(!rows.throughToOne)
    return clause;

   if(operator==NSNotEqualToPredicateOperatorType)
    return [NSString stringWithFormat:@"(%@ IS NULL OR %@)",rows.ownerKey,clause];

   return [NSString stringWithFormat:@"(%@ IS NOT NULL AND %@)",rows.ownerKey,clause];
}

/* Whether expression is the distance of a point from another
   (CDDistance.h). */
static BOOL isDistanceExpression(NSExpression *expression){
   return [expression expressionType]==NSFunctionExpressionType && [[expression function] isEqualToString:CDDistanceFunctionName];
}

/* The SQL of a distance expression: the distance between the point the
   operand names - a composite with latitude and longitude - and the
   constant point of the arguments; its latitude and longitude columns,
   and the constant point, into the rest.  nil when it does not translate. */
-(NSString *)_distanceSQLOf:(NSExpression *)expression scope:(const CDPredicateScope *)scope
                   latitude:(NSString **)latitudeColumn longitude:(NSString **)longitudeColumn
                      point:(double *)point {
   NSArray *arguments=[expression arguments];
   CDKeyPath path;

   if([arguments count]!=2 || !resolveKeyPathExpression(scope,[expression operand],&path))
    return nil;

   NSUInteger i;

   for(i=0;i<2;i++){
    NSExpression *argument=[arguments objectAtIndex:i];
    id            value=([argument expressionType]==NSConstantValueExpressionType)?resolvedConstantValue([argument constantValue]):nil;

    if(![value isKindOfClass:[NSNumber class]] || sqlDoubleLiteral([value doubleValue])==nil)
     return nil;
    point[i]=[value doubleValue];
   }

   NSString *columns[2];
   NSArray  *names=[NSArray arrayWithObjects:@"latitude",@"longitude",nil];

   for(i=0;i<2;i++){
    CDKeyPath              element=path;
    NSPropertyDescription *property=nil;

    element.keys=[path.keys arrayByAddingObject:[names objectAtIndex:i]];
    columns[i]=[self _columnForKeyPath:element scope:scope property:&property];
    if(columns[i]==nil || ![property isKindOfClass:[NSAttributeDescription class]] ||
       ([(NSAttributeDescription *)property attributeType]!=NSDoubleAttributeType && [(NSAttributeDescription *)property attributeType]!=NSFloatAttributeType))
     return nil;
   }

   *latitudeColumn=columns[0];
   *longitudeColumn=columns[1];
   return [NSString stringWithFormat:@"cd_distance(%@, %@, %@, %@)",columns[0],columns[1],sqlDoubleLiteral(point[0]),sqlDoubleLiteral(point[1])];
}

/* A comparison of a distance, as a Double attribute's would be - nil, the
   distance of a point without one, compares as nil does - and, where it
   keeps only nearer rows, within the circle's bounding box. */
-(NSString *)_translateDistanceOf:(NSExpression *)lhs operator:(NSPredicateOperatorType)operator rhs:(NSExpression *)rhs scope:(const CDPredicateScope *)scope bindings:(NSMutableArray *)bindings {
   NSString *latitudeColumn=nil,*longitudeColumn=nil;
   double    point[2];
   NSString *distance=[self _distanceSQLOf:lhs scope:scope latitude:&latitudeColumn longitude:&longitudeColumn point:point];

   if(distance==nil)
    return nil;

   NSString *clause=[self _clauseForColumn:distance property:elementAttribute(NSDoubleAttributeType) operator:operator options:0 rhs:rhs scope:scope bindings:bindings];

   if(clause==nil)
    return nil;

   id radius=nil;

   if((operator==NSLessThanPredicateOperatorType || operator==NSLessThanOrEqualToPredicateOperatorType) &&
      [rhs expressionType]==NSConstantValueExpressionType)
    radius=resolvedConstantValue([rhs constantValue]);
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

-(NSString *)_translateComparisonPredicate:(NSComparisonPredicate *)comparison scope:(const CDPredicateScope *)scope bindings:(NSMutableArray *)bindings {
   NSComparisonPredicateModifier modifier=[comparison comparisonPredicateModifier];

   /* ALL is refused by Apple's store; it is evaluated in memory, but over
      an array of values (below). */
   if(modifier!=NSDirectPredicateModifier && modifier!=NSAnyPredicateModifier && modifier!=NSAllPredicateModifier)
    return nil;

   NSComparisonPredicateOptions options=[comparison options];

   /* Only exact and [c] matches translate exactly; diacritic- or
      locale-sensitive matching happens in memory. */
   if((options&~NSCaseInsensitivePredicateOption)!=0)
    return nil;

   NSExpression           *lhs=[comparison leftExpression];
   NSExpression           *rhs=[comparison rightExpression];
   NSPredicateOperatorType operator=[comparison predicateOperatorType];

   /* Membership of an array of values: 'a' IN tags, and tags CONTAINS
      'a', which for an array is the same question (and which ignores
      [c], so that is left to memory). */
   if(modifier==NSDirectPredicateModifier && options==0 &&
      ((operator==NSInPredicateOperatorType && [lhs expressionType]==NSConstantValueExpressionType) ||
       (operator==NSContainsPredicateOperatorType && [rhs expressionType]==NSConstantValueExpressionType))){
    NSExpression   *array=(operator==NSInPredicateOperatorType)?rhs:lhs;
    NSExpression   *member=(operator==NSInPredicateOperatorType)?lhs:rhs;
    CDKeyPath       path;
    NSAttributeType elementType=NSUndefinedAttributeType;
    NSString       *column=resolveKeyPathExpression(scope,array,&path)?[self _arrayColumnForKeyPath:path scope:scope elementType:&elementType]:nil;

    if(column!=nil)
     return [self _clauseForArrayColumn:column elementType:elementType modifier:NSAnyPredicateModifier operator:NSEqualToPredicateOperatorType options:0 rhs:member scope:scope bindings:bindings];
   }

   /* Normalize to <value> <operator> <constant or value>, flipping the
      operator when the predicate was written the other way around. */
   if([lhs expressionType]==NSConstantValueExpressionType && [rhs expressionType]!=NSConstantValueExpressionType){
    if(modifier!=NSDirectPredicateModifier)
     return nil;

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

   if(modifier==NSDirectPredicateModifier){
    BOOL      isCount=NO;
    NSString *clause=[self _translateCountOf:lhs operator:operator options:options rhs:rhs scope:scope bindings:bindings isCount:&isCount];

    if(isCount)
     return clause;
    if(isDistanceExpression(lhs))
     return (options==0)?[self _translateDistanceOf:lhs operator:operator rhs:rhs scope:scope bindings:bindings]:nil;
   }

   CDKeyPath path;

   if(!resolveKeyPathExpression(scope,lhs,&path))
    return nil;

   NSAttributeType elementType=NSUndefinedAttributeType;
   NSString       *arrayColumn=[self _arrayColumnForKeyPath:path scope:scope elementType:&elementType];

   if(arrayColumn!=nil){
    if(modifier!=NSDirectPredicateModifier)
     return [self _clauseForArrayColumn:arrayColumn elementType:elementType modifier:modifier operator:operator options:options rhs:rhs scope:scope bindings:bindings];

    /* The array itself: only whether there is one. */
    id constant=([rhs expressionType]==NSConstantValueExpressionType)?resolvedConstantValue([rhs constantValue]):rhs;

    if((constant==nil || constant==[NSNull null]) && options==0 &&
       (operator==NSEqualToPredicateOperatorType || operator==NSNotEqualToPredicateOperatorType))
     return [NSString stringWithFormat:@"%@ IS %@NULL",arrayColumn,(operator==NSEqualToPredicateOperatorType)?@"":@"NOT "];
    return nil;
   }

   if(modifier==NSAllPredicateModifier)
    return nil;

   if(modifier==NSAnyPredicateModifier)
    return [self _translateAnyComparisonOfKeyPath:path operator:operator options:options rhs:rhs scope:scope bindings:bindings];

   NSPropertyDescription *property=nil;
   NSString              *column=[self _columnForKeyPath:path scope:scope property:&property];

   if(column==nil)
    return nil;

   return [self _clauseForColumn:column property:property operator:operator options:options rhs:rhs scope:scope bindings:bindings];
}

/* Translates predicate into a SQL boolean expression in scope, appending
   the bound parameter values to bindings in the order their placeholders
   appear.  Returns nil when the predicate contains constructs that cannot
   be translated exactly. */
-(NSString *)_translatePredicate:(NSPredicate *)predicate scope:(const CDPredicateScope *)scope bindings:(NSMutableArray *)bindings {
   if([predicate isKindOfClass:[NSCompoundPredicate class]]){
    NSCompoundPredicate *compound=(NSCompoundPredicate *)predicate;
    NSArray             *subpredicates=[compound subpredicates];
    NSMutableArray      *clauses=[NSMutableArray array];

    for(NSPredicate *subpredicate in subpredicates){
     NSString *clause=[self _translatePredicate:subpredicate scope:scope bindings:bindings];

     if(clause==nil)
      return nil;

     [clauses addObject:clause];
    }

    switch([compound compoundPredicateType]){
     case NSNotPredicateType:
      if([clauses count]!=1)
       return nil;
      return [NSString stringWithFormat:@"NOT (%@)",[clauses objectAtIndex:0]];
     case NSAndPredicateType:
      if([clauses count]==0)
       return @"1"; /* empty AND is true */
      return [NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" AND "]];
     case NSOrPredicateType:
      if([clauses count]==0)
       return @"0"; /* empty OR is false */
      return [NSString stringWithFormat:@"(%@)",[clauses componentsJoinedByString:@" OR "]];
     default:
      return nil;
    }
   }

   if([predicate isKindOfClass:[NSComparisonPredicate class]])
    return [self _translateComparisonPredicate:(NSComparisonPredicate *)predicate scope:scope bindings:bindings];

   /* Constant predicates ([NSPredicate predicateWithValue:]). */
   if([predicate isEqual:[NSPredicate predicateWithValue:YES]])
    return @"1";
   if([predicate isEqual:[NSPredicate predicateWithValue:NO]])
    return @"0";

   return nil;
}

-(NSString *)_translatePredicate:(NSPredicate *)predicate entity:(NSEntityDescription *)entity allowingSubqueries:(BOOL)allowingSubqueries bindings:(NSMutableArray *)bindings {
   NSUInteger       aliasCount=0;
   CDPredicateScope scope={ entity,NO,allowingSubqueries,&aliasCount,nil,nil,nil,NULL };

   return [self _translatePredicate:predicate scope:&scope bindings:bindings];
}

/* Translates predicate into a SQL boolean expression over entity's table,
   appending the bound parameter values to bindings.  Returns nil when the
   predicate contains constructs that cannot be translated exactly.

   Key paths through relationships are subqueries correlated with the
   fetched row, as in Apple's store: through to-ones, a lookup of the
   value by primary key; through a to-many - ANY, @count, SUBQUERY - an
   EXISTS or a COUNT(*) over its members.  The fetched table keeps no
   alias, so the rest of the query, and every other user of a WHERE
   clause, is untouched. */
-(NSString *)_translatePredicate:(NSPredicate *)predicate entity:(NSEntityDescription *)entity bindings:(NSMutableArray *)bindings {
   NSString *clause=[self _translatePredicate:predicate entity:entity allowingSubqueries:YES bindings:bindings];
   NSString *rtree=(clause!=nil)?[self _rtreeConditionForPredicate:predicate entity:entity]:nil;

   /* An R-tree index finds the rows that may match first. */
   return (rtree!=nil)?[NSString stringWithFormat:@"%@ AND (%@)",rtree,clause]:clause;
}

/* Translates the sort descriptors into an ORDER BY fragment, or nil when
   a descriptor cannot be evaluated by SQLite exactly. */
-(NSString *)_translateSortDescriptors:(NSArray *)sortDescriptors entity:(NSEntityDescription *)entity {
   NSMutableArray *terms=[NSMutableArray array];

   for(NSSortDescriptor *descriptor in sortDescriptors){
    NSString *key=[descriptor key];

    if(key==nil)
     return nil;

    /* A key path is sorted by here only when it names an element of a
       composite, which has a column ("location.latitude"). */
    NSPropertyDescription *property=[columnPropertiesForEntityChain(entity) objectForKey:key];

    if(![property isKindOfClass:[NSAttributeDescription class]] || !attributeComparesExactlyInSQL((NSAttributeDescription *)property))
     return nil;

    SEL       selector=[descriptor selector];
    NSString *selectorName=(selector!=NULL)?NSStringFromSelector(selector):nil;
    NSString *collate;

    if(selectorName==nil || [selectorName isEqualToString:@"compare:"])
     collate=@"";
    else if([selectorName isEqualToString:@"caseInsensitiveCompare:"])
     collate=@" COLLATE NOCASE";
    else
     return nil;

    [terms addObject:[NSString stringWithFormat:@"\"%@\"%@ %@",columnOf(entity,key),collate,[descriptor ascending]?@"ASC":@"DESC"]];
   }

   return [terms componentsJoinedByString:@", "];
}

/* ------------------------------------------------------------------ */
#pragma mark - Fetching
/* ------------------------------------------------------------------ */

-(NSArray *)_fetchObjectIDsForEntity:(NSEntityDescription *)entity includesSubentities:(BOOL)includesSubentities whereSQL:(NSString *)whereSQL bindings:(NSArray *)bindings orderBySQL:(NSString *)orderBySQL fetchLimit:(NSUInteger)fetchLimit fetchOffset:(NSUInteger)fetchOffset error:(NSError **)error {
   if([_entityIDs objectForKey:[entity name]]==nil)
    return [NSArray array];

   NSMutableArray *entityIDs=[NSMutableArray array];

   if(includesSubentities)
    [self _collectEntityIDsOfEntity:entity into:entityIDs];
   else
    [entityIDs addObject:[NSNumber numberWithLongLong:[self _entityIDForEntity:entity]]];

   /* The Z_ENT list holds one trusted integer literal per entity in the
      model subtree, so it is bounded by the model size (and by
      SQLITE_MAX_SQL_LENGTH, not the bound-parameter limit); it never
      needs batching. */
   NSString *sql=[NSString stringWithFormat:@"SELECT Z_PK, Z_ENT FROM \"%@\" WHERE Z_ENT IN (%@)",tableNameForEntity(entity),[entityIDs componentsJoinedByString:@", "]];

   if(whereSQL!=nil)
    sql=[sql stringByAppendingFormat:@" AND (%@)",whereSQL];

   if([orderBySQL length]>0)
    sql=[sql stringByAppendingFormat:@" ORDER BY %@, Z_PK",orderBySQL];
   else
    sql=[sql stringByAppendingString:@" ORDER BY Z_PK"];

   if(fetchLimit>0 || fetchOffset>0)
    sql=[sql stringByAppendingFormat:@" LIMIT %lld OFFSET %llu",fetchLimit>0?(long long)fetchLimit:-1LL,(unsigned long long)fetchOffset];

   sqlite3_stmt *statement=prepareStatement(DATABASE,sql,error);

   if(statement==NULL)
    return nil;

   int parameterIndex=1;

   for(NSDictionary *binding in bindings)
    bindPredicateValue(statement,parameterIndex++,binding);

   NSMutableArray *result=[NSMutableArray array];

   while(sqlite3_step(statement)==SQLITE_ROW){
    long long            primaryKey=sqlite3_column_int64(statement,0);
    long long            entityID=sqlite3_column_int64(statement,1);
    NSEntityDescription *rowEntity=[self _entityForEntityID:entityID];

    if(rowEntity==nil)
     rowEntity=entity;

    [result addObject:[[self newObjectIDForEntity:rowEntity referenceObject:referenceObjectForPrimaryKey(primaryKey)] autorelease]];
   }

   sqlite3_finalize(statement);

   return result;
}

/* Answers whether a fetch of this request would be answered by SQLite
   whole: its predicate and its sort descriptors translated, nothing left
   to evaluate or sort in memory.  A caller with a bound of its own - so
   many rows read and no more - asks this, by respondsToSelector:, before
   it fetches; the fetch answers rightly either way, only reading more
   when the answer is no.  The SQL stores in Backends/ answer it too. */
-(BOOL)_answersFetchRequestInDatabase:(NSFetchRequest *)request {
   NSEntityDescription *entity=nil;

   /* A request made with an entity's name has no entity until a context
      has run it. */
   if([request entityName]!=nil)
    entity=[[[[self persistentStoreCoordinator] managedObjectModel] entitiesByName] objectForKey:[request entityName]];
   if(entity==nil)
    entity=[request entity];
   if(entity==nil)
    return NO;

   if([request predicate]!=nil && [self _translatePredicate:[request predicate] entity:entity bindings:[NSMutableArray array]]==nil)
    return NO;

   if([request resultType]!=NSCountResultType && [[request sortDescriptors] count]>0 &&
      [self _translateSortDescriptors:[request sortDescriptors] entity:entity]==nil)
    return NO;

   return YES;
}

-(id)_executeFetchRequest:(NSFetchRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   NSEntityDescription *entity=[request entity];

   /* Predicates and sort descriptors are translated to SQL when possible;
      anything that would not translate exactly is evaluated in memory.
      The offset/limit can only be pushed down to SQLite when nothing is
      evaluated in memory (otherwise it would change the result). */
   NSMutableArray *bindings=[NSMutableArray array];
   NSString       *whereSQL=nil;
   BOOL            predicateInSQL=YES;

   if([request predicate]!=nil){
    whereSQL=[self _translatePredicate:[request predicate] entity:entity bindings:bindings];
    predicateInSQL=(whereSQL!=nil);

    if(!predicateInSQL)
     [bindings removeAllObjects];
   }

   /* NSCountResultType: ordering cannot change a count, so sort
      descriptors are ignored; when the predicate runs in SQL the count
      comes straight from the fetched keys, without materializing
      objects. */
   BOOL countOnly=([request resultType]==NSCountResultType);

   NSString *orderBySQL=nil;
   BOOL      sortsInSQL=YES;

   if(!countOnly && [[request sortDescriptors] count]>0){
    orderBySQL=[self _translateSortDescriptors:[request sortDescriptors] entity:entity];
    sortsInSQL=(orderBySQL!=nil);
   }

   BOOL       filtersInMemory=(!predicateInSQL || !sortsInSQL);
   NSUInteger sqlLimit=filtersInMemory?0:[request fetchLimit];
   NSUInteger sqlOffset=filtersInMemory?0:[request fetchOffset];

   NSArray *objectIDs=[self _fetchObjectIDsForEntity:entity includesSubentities:[request includesSubentities] whereSQL:whereSQL bindings:bindings orderBySQL:orderBySQL fetchLimit:sqlLimit fetchOffset:sqlOffset error:error];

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

   if([request predicate]!=nil && !predicateInSQL){
    CDRowsOfStore rows={ self,context };

    [objects filterUsingPredicate:CDPredicateReplacingObjectIDs([request predicate],CDContextObjectForObjectID,&rows)];
   }

   /* Filtering preserves order, so a SQL-applied sort survives in-memory
      predicate evaluation. */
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

   /* Dictionary rows reflect the persisted state (committed values),
      never pending context changes, matching Apple's documented
      NSDictionaryResultType behavior.  Keys come from propertiesToFetch
      when set, otherwise every attribute. */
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

/* Updates the join table and foreign-key backed to-many relationships of
   object so that they match the object's in-memory state. */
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

     NSString *deleteSQL=[NSString stringWithFormat:@"DELETE FROM \"%@\" WHERE \"%@\" = %lld",[join objectForKey:@"table"],[join objectForKey:@"ownerColumn"],primaryKey];

     if(!executeSQL(DATABASE,deleteSQL,error))
      return NO;

     /* Both sides of a many-to-many rewrite the same join rows, so
        every insert carries BOTH order columns - otherwise whichever
        side saves last would wipe the other side's order. */
     NSRelationshipDescription *inverse=[relationship inverseRelationship];
     long long                  position=0;

     for(NSManagedObject *member in members){
      long long        memberKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:[member objectID]]);
      NSMutableString *columns=[NSMutableString stringWithFormat:@"\"%@\", \"%@\"",[join objectForKey:@"ownerColumn"],[join objectForKey:@"destinationColumn"]];
      NSMutableString *values=[NSMutableString stringWithFormat:@"%lld, %lld",primaryKey,memberKey];

      if([relationship isOrdered]){
       [columns appendFormat:@", \"%@\"",orderColumnForRelationship(relationship)];
       [values appendFormat:@", %lld",position];
      }

      if([inverse isOrdered]){
       id        memberSide=[member valueForKey:[inverse name]];
       NSUInteger inversePosition=(memberSide!=nil)?[memberSide indexOfObject:object]:NSNotFound;

       [columns appendFormat:@", \"%@\"",memberOrderColumnForRelationship(relationship)];
       if(inversePosition!=NSNotFound)
        [values appendFormat:@", %llu",(unsigned long long)inversePosition];
       else
        [values appendString:@", NULL"];
      }

      NSString *insertSQL=[NSString stringWithFormat:@"INSERT OR REPLACE INTO \"%@\" (%@) VALUES (%@)",[join objectForKey:@"table"],columns,values];

      if(!executeSQL(DATABASE,insertSQL,error))
       return NO;
      position++;
     }
    }
    else {
     /* Foreign key on the destination table (inverse is to-one). */
     NSRelationshipDescription *inverse=[relationship inverseRelationship];
     NSString                  *destinationTable=tableNameForEntity([relationship destinationEntity]);
     NSString                  *foreignKeyColumn=columnOfProperty(inverse);

     /* A member that left an ordered to-many keeps no place in it. */
     NSString *clearOrder=[relationship isOrdered]?[NSString stringWithFormat:@", \"%@\" = NULL",foreignKeyOrderColumn(relationship)]:@"";
     NSString *clearSQL=[NSString stringWithFormat:@"UPDATE \"%@\" SET \"%@\" = NULL%@ WHERE \"%@\" = %lld%@",destinationTable,foreignKeyColumn,clearOrder,foreignKeyColumn,primaryKey,[self _onlyRowsOfEntity:[relationship destinationEntity] column:@"Z_ENT"]];

     if(!executeSQL(DATABASE,clearSQL,error))
      return NO;

     long long position=0;

     for(NSManagedObject *member in members){
      long long memberKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:[member objectID]]);
      NSString *setSQL;

      if([relationship isOrdered])
       setSQL=[NSString stringWithFormat:@"UPDATE \"%@\" SET \"%@\" = %lld, \"%@\" = %lld WHERE Z_PK = %lld",destinationTable,foreignKeyColumn,primaryKey,foreignKeyOrderColumn(relationship),position,memberKey];
      else
       setSQL=[NSString stringWithFormat:@"UPDATE \"%@\" SET \"%@\" = %lld WHERE Z_PK = %lld",destinationTable,foreignKeyColumn,primaryKey,memberKey];

      if(!executeSQL(DATABASE,setSQL,error))
       return NO;
      position++;
     }
    }
   }

   return YES;
}

-(CDSQLiteRowLayout *)_rowLayoutForEntity:(NSEntityDescription *)entity error:(NSError **)error {
   CDSQLiteRowLayout *layout=[_rowLayouts objectForKey:[entity name]];

   if(layout!=nil)
    return layout;

   NSDictionary   *chain=columnPropertiesForEntityChain(entity);
   NSMutableArray *properties=[NSMutableArray array];
   NSMutableArray *keys=[NSMutableArray array];
   NSMutableArray *external=[NSMutableArray array];
   NSMutableArray *columns=[NSMutableArray array];
   NSString       *table=tableNameForEntity(entity);

   for(NSString *name in [[chain allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    NSPropertyDescription *property=[chain objectForKey:name];

    if([property isKindOfClass:[NSDerivedAttributeDescription class]] &&
       [(NSDerivedAttributeDescription *)property _generatedColumnSourceName]!=nil)
     continue;   /* computed by SQLite */
    if([property isKindOfClass:[NSRelationshipDescription class]] && [(NSRelationshipDescription *)property isToMany])
     continue;
    if(![property isKindOfClass:[NSAttributeDescription class]] && ![property isKindOfClass:[NSRelationshipDescription class]])
     continue;

    [properties addObject:property];
    [keys addObject:name];
    [columns addObject:[NSString stringWithFormat:@"\"%@\"",columnOf(entity,name)]];
    if(attributeStoresExternally(property) && !isCompositeLeafKey(name))   /* an element is kept in its column */
     [external addObject:property];
   }

   NSMutableArray *insertColumns=[NSMutableArray arrayWithObjects:@"Z_PK",@"Z_ENT",@"Z_OPT",nil];
   NSMutableArray *placeholders=[NSMutableArray arrayWithObjects:@"?",@"?",@"?",nil];
   NSMutableArray *assignments=[NSMutableArray arrayWithObject:@"Z_OPT = Z_OPT + 1"];

   [insertColumns addObjectsFromArray:columns];
   for(NSString *column in columns){
    [placeholders addObject:@"?"];
    [assignments addObject:[column stringByAppendingString:@" = ?"]];
   }

   layout=[[[CDSQLiteRowLayout alloc] init] autorelease];
   layout->properties=[properties copy];
   layout->keys=[keys copy];
   layout->externalAttributes=[external copy];
   layout->insert=prepareStatement(DATABASE,[NSString stringWithFormat:@"INSERT INTO \"%@\" (%@) VALUES (%@)",table,[insertColumns componentsJoinedByString:@", "],[placeholders componentsJoinedByString:@", "]],error);
   layout->update=prepareStatement(DATABASE,[NSString stringWithFormat:@"UPDATE \"%@\" SET %@ WHERE Z_PK = ?",table,[assignments componentsJoinedByString:@", "]],error);
   layout->updateAtVersion=prepareStatement(DATABASE,[NSString stringWithFormat:@"UPDATE \"%@\" SET %@ WHERE Z_PK = ? AND Z_OPT = ?",table,[assignments componentsJoinedByString:@", "]],error);
   if([external count]>0){
    NSMutableArray *read=[NSMutableArray arrayWithObject:@"Z_OPT"];

    for(NSAttributeDescription *attribute in external)
     [read addObject:[NSString stringWithFormat:@"\"%@\"",columnOf(entity,[attribute name])]];
    layout->readExternal=prepareStatement(DATABASE,[NSString stringWithFormat:@"SELECT %@ FROM \"%@\" WHERE Z_PK = ?",[read componentsJoinedByString:@", "],table],error);
   }
   if(layout->insert==NULL || layout->update==NULL || layout->updateAtVersion==NULL || ([external count]>0 && layout->readExternal==NULL))
    return nil;

   if(_rowLayouts==nil)
    _rowLayouts=[[NSMutableDictionary alloc] init];
   [_rowLayouts setObject:layout forKey:[entity name]];
   return layout;
}

-(BOOL)_writeRowForObject:(NSManagedObject *)object isInsert:(BOOL)isInsert error:(NSError **)error {
   NSEntityDescription *entity=[object entity];
   CDSQLiteRowLayout   *layout=[self _rowLayoutForEntity:entity error:error];
   long long            primaryKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:[object objectID]]);
   NSMutableDictionary *storedExternal=nil;
   BOOL                 rowAsRead=NO;

   if(layout==nil)
    return NO;

   /* What an updated row holds for its external values now: a value the
      object has not changed keeps its file, while the row is the version
      the object read; one it has changed lets go of its file. */
   if(!isInsert && layout->readExternal!=NULL){
    sqlite3_stmt *statement=layout->readExternal;

    storedExternal=[NSMutableDictionary dictionary];
    sqlite3_reset(statement);
    sqlite3_bind_int64(statement,1,primaryKey);
    if(sqlite3_step(statement)==SQLITE_ROW){
     NSUInteger i;

     rowAsRead=([object _storeVersion]!=0 && (unsigned long long)sqlite3_column_int64(statement,0)==[object _storeVersion]);
     for(i=0;i<[layout->externalAttributes count];i++)
      if(sqlite3_column_type(statement,(int)i+1)!=SQLITE_NULL)
       [storedExternal setObject:[NSData dataWithBytes:sqlite3_column_blob(statement,(int)i+1) length:sqlite3_column_bytes(statement,(int)i+1)]
                          forKey:[[layout->externalAttributes objectAtIndex:i] name]];
    }
    sqlite3_reset(statement);
   }

   NSUInteger      count=[layout->properties count];
   NSMutableArray *values=[NSMutableArray arrayWithCapacity:count]; /* NSNull for none */
   NSUInteger      i;

   for(i=0;i<count;i++){
    NSPropertyDescription *property=[layout->properties objectAtIndex:i];
    NSString              *name=[layout->keys objectAtIndex:i];
    id                     value=nil;

    if(attributeStoresExternally(property) && !isCompositeLeafKey(name)){
     NSData *stored=[storedExternal objectForKey:name];

     if(rowAsRead && ![[object _changedPersistentKeys] containsObject:name])
      value=stored;
     else {
      NSData *current=[object valueForKey:name];

      if(externalReferenceName([stored bytes],[stored length])!=nil)
       [_externalDataReleased addObject:externalReferenceName([stored bytes],[stored length])];
      if(current!=nil && (value=[self _storedExternalValue:current error:error])==nil)
       return NO;
     }
    }
    else if([property isKindOfClass:[NSDerivedAttributeDescription class]])
     /* Every derivation but a same-table generated column is recomputed
        here, at save. */
     value=[(NSDerivedAttributeDescription *)property _derivedValueForObject:object];
    else if([property isKindOfClass:[NSAttributeDescription class]])
     value=isCompositeLeafKey(name)?[object valueForKeyPath:name]:[object valueForKey:name];
    else {
     NSManagedObject *destination=[object valueForKey:name];

     if(destination!=nil)
      value=[NSNumber numberWithLongLong:primaryKeyFromReferenceObject([self referenceObjectForObjectID:[destination objectID]])];
    }
    [values addObject:(value!=nil)?value:(id)[NSNull null]];
   }

   /* Optimistic locking: an object that holds the row's version writes
      only over that version.  (Read after the values above, which may
      have realized the object's committed values -- and with them the
      version -- just now.) */
   unsigned long long expectedVersion=isInsert?0:[object _storeVersion];
   sqlite3_stmt      *statement=isInsert?layout->insert:(expectedVersion!=0)?layout->updateAtVersion:layout->update;
   int                index=1;

   sqlite3_reset(statement);
   sqlite3_clear_bindings(statement);

   if(isInsert){
    sqlite3_bind_int64(statement,index++,primaryKey);
    sqlite3_bind_int64(statement,index++,[self _entityIDForEntity:entity]);
    sqlite3_bind_int64(statement,index++,1);
   }

   for(i=0;i<count;i++){
    NSPropertyDescription *property=[layout->properties objectAtIndex:i];
    id                     value=[values objectAtIndex:i];

    if(value==[NSNull null])
     sqlite3_bind_null(statement,index++);
    else if([property isKindOfClass:[NSAttributeDescription class]])
     bindAttributeValue(statement,index++,(NSAttributeDescription *)property,value);
    else
     sqlite3_bind_int64(statement,index++,[value longLongValue]);
   }

   if(!isInsert){
    sqlite3_bind_int64(statement,index++,primaryKey);
    if(expectedVersion!=0)
     sqlite3_bind_int64(statement,index++,(sqlite3_int64)expectedVersion);
   }

   BOOL result=(sqlite3_step(statement)==SQLITE_DONE);

   sqlite3_reset(statement);

   if(!result){
    if(error!=NULL)
     *error=sqliteError(DATABASE,NSPersistentStoreSaveError,[NSString stringWithFormat:@"unable to save %@",[entity name]]);
    return NO;
   }

   if(!isInsert && expectedVersion!=0 && sqlite3_changes(DATABASE)==0){
    if(error!=NULL)
     *error=[self _conflictErrorForObject:object expectedVersion:expectedVersion];
    return NO;
   }

   /* To-many relationships (join rows and ordered Z_FOK columns) are
      written by _executeSaveRequest AFTER every row exists - an owner
      saved before its members would otherwise UPDATE rows that are not
      there yet. */
   return YES;
}

/* The conflict a write met: the row moved on from the version the object
   holds, or is gone (a new version of 0).  Reported as a merge conflict,
   for the context's merge policy. */
-(NSError *)_conflictErrorForObject:(NSManagedObject *)object expectedVersion:(unsigned long long)expectedVersion {
   NSManagedObjectID      *objectID=[object objectID];
   NSIncrementalStoreNode *node=[self newValuesForObjectWithID:objectID withContext:nil error:NULL];
   NSMutableDictionary    *row=nil;

   if(node!=nil){
    NSDictionary *attributes=[[objectID entity] attributesByName];

    row=[NSMutableDictionary dictionary];
    for(NSString *name in attributes){
     id value=[node valueForPropertyDescription:[attributes objectForKey:name]];

     if(value!=nil && value!=[NSNull null])
      [row setObject:value forKey:name];
    }
   }

   NSMergeConflict *conflict=[[[NSMergeConflict alloc] initWithSource:object
                                                           newVersion:(NSUInteger)((node!=nil)?[node version]:0)
                                                           oldVersion:(NSUInteger)expectedVersion
                                                       cachedSnapshot:row
                                                    persistedSnapshot:row] autorelease];
   [node release];

   NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];

   [userInfo setObject:@"The row changed since it was read." forKey:NSLocalizedDescriptionKey];
   [userInfo setObject:[NSArray arrayWithObject:conflict] forKey:NSPersistentStoreSaveConflictsErrorKey];
   return [NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreSaveConflictsError userInfo:userInfo];
}

-(BOOL)_deleteRowForObject:(NSManagedObject *)object error:(NSError **)error {
   unsigned long long expectedVersion=[object _storeVersion];

   if(![self _deleteRowWithEntity:[object entity]
                       primaryKey:primaryKeyFromReferenceObject([self referenceObjectForObjectID:[object objectID]])
                  expectedVersion:expectedVersion
                            error:error])
    return NO;

   /* Optimistic locking: a delete of a version the row no longer has
      deleted nothing, and is a conflict. */
   if(expectedVersion!=0 && sqlite3_changes(DATABASE)==0){
    if(error!=NULL)
     *error=[self _conflictErrorForObject:object expectedVersion:expectedVersion];
    return NO;
   }
   return YES;
}

-(BOOL)_deleteRowWithEntity:(NSEntityDescription *)entity primaryKey:(long long)primaryKey error:(NSError **)error {
   return [self _deleteRowWithEntity:entity primaryKey:primaryKey expectedVersion:0 error:error];
}

/* expectedVersion 0 deletes whatever version the row has. */
-(BOOL)_deleteRowWithEntity:(NSEntityDescription *)entity primaryKey:(long long)primaryKey expectedVersion:(unsigned long long)expectedVersion error:(NSError **)error {
   NSDictionary *properties=propertiesForEntityChain(entity);

   /* Clean up any join-table rows referencing the deleted row.  Rows
      where the object is the relationship's owner are found through its
      own relationships; rows where it is the destination of another
      entity's inverse-less to-many relationship must be swept from that
      relationship's side. */
   for(NSString *name in properties){
    NSPropertyDescription *property=[properties objectForKey:name];

    if(![property isKindOfClass:[NSRelationshipDescription class]])
     continue;

    NSRelationshipDescription *relationship=(NSRelationshipDescription *)property;

    if(relationshipUsesJoinTable(relationship)){
     NSDictionary *join=[self _joinSpecForRelationship:relationship];
     NSString     *sql=[NSString stringWithFormat:@"DELETE FROM \"%@\" WHERE \"%@\" = %lld",[join objectForKey:@"table"],[join objectForKey:@"ownerColumn"],primaryKey];

     if(!executeSQL(DATABASE,sql,error))
      return NO;
    }
   }

   for(NSEntityDescription *check in [self _storeEntities]){
    for(NSRelationshipDescription *relationship in [[check relationshipsByName] allValues]){
     if(!relationshipUsesJoinTable(relationship) || [relationship inverseRelationship]!=nil)
      continue;
     if(![entity _isKindOfEntity:[relationship destinationEntity]] && ![[relationship destinationEntity] _isKindOfEntity:entity])
      continue;

     NSDictionary *join=[self _joinSpecForRelationship:relationship];
     NSString     *sql=[NSString stringWithFormat:@"DELETE FROM \"%@\" WHERE \"%@\" = %lld",[join objectForKey:@"table"],[join objectForKey:@"destinationColumn"],primaryKey];

     if(!executeSQL(DATABASE,sql,error))
      return NO;
    }
   }

   /* Its external values' files go when the save does. */
   if(![self _releaseExternalDataOfAttributes:[self _externalAttributesOfEntity:entity] entity:entity
                                        where:[NSString stringWithFormat:@"Z_PK = %lld",primaryKey] bindings:nil error:error])
    return NO;

   NSString *sql=(expectedVersion!=0)
      ?[NSString stringWithFormat:@"DELETE FROM \"%@\" WHERE Z_PK = %lld AND Z_OPT = %llu",tableNameForEntity(entity),primaryKey,expectedVersion]
      :[NSString stringWithFormat:@"DELETE FROM \"%@\" WHERE Z_PK = %lld",tableNameForEntity(entity),primaryKey];

   return executeSQL(DATABASE,sql,error);
}

-(id)_executeSaveRequest:(NSSaveChangesRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   if(!executeSQL(DATABASE,@"BEGIN",error))
    return nil;

   for(NSManagedObject *object in [request insertedObjects]){
    if(![self _writeRowForObject:object isInsert:YES error:error]){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }
   }

   for(NSManagedObject *object in [request updatedObjects]){
    if(![self _writeRowForObject:object isInsert:NO error:error]){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }
   }

   /* Every row exists now; write join rows and ordered positions. */
   for(NSManagedObject *object in [request insertedObjects]){
    if(![self _writeToManyRelationshipsForObject:object error:error]){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }
   }

   for(NSManagedObject *object in [request updatedObjects]){
    if(![self _writeToManyRelationshipsForObject:object error:error]){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }
   }

   /* Tombstones read committed values, so capture them before the rows
      are deleted (they are, in fact, read from the objects, but keep
      the ordering conservative). */
   NSUInteger changeCount=[[request insertedObjects] count]+[[request updatedObjects] count]+[[request deletedObjects] count];

   if(_historyTracking && changeCount>0){
    long long transactionID=[self _recordHistoryTransactionWithContext:context error:error];

    if(transactionID==0){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }

    for(NSManagedObject *object in [request insertedObjects]){
     if(![self _recordHistoryChangeInTransaction:transactionID type:NSPersistentHistoryChangeTypeInsert entity:[object entity] primaryKey:[self _primaryKeyOfObjectID:[object objectID]] updatedProperties:nil tombstone:nil error:error]){
      executeSQL(DATABASE,@"ROLLBACK",NULL);
      return nil;
     }
    }

    for(NSManagedObject *object in [request updatedObjects]){
     NSArray  *changedKeys=[[object _changedPersistentKeys] sortedArrayUsingSelector:@selector(compare:)];
     NSString *updatedProperties=([changedKeys count]>0)?[changedKeys componentsJoinedByString:@","]:nil;

     if(![self _recordHistoryChangeInTransaction:transactionID type:NSPersistentHistoryChangeTypeUpdate entity:[object entity] primaryKey:[self _primaryKeyOfObjectID:[object objectID]] updatedProperties:updatedProperties tombstone:nil error:error]){
      executeSQL(DATABASE,@"ROLLBACK",NULL);
      return nil;
     }
    }

    for(NSManagedObject *object in [request deletedObjects]){
     NSData *tombstone=[self _tombstoneForEntity:[object entity] values:[object committedValuesForKeys:preservedAttributeNames([object entity])]];

     if(![self _recordHistoryChangeInTransaction:transactionID type:NSPersistentHistoryChangeTypeDelete entity:[object entity] primaryKey:[self _primaryKeyOfObjectID:[object objectID]] updatedProperties:nil tombstone:tombstone error:error]){
      executeSQL(DATABASE,@"ROLLBACK",NULL);
      return nil;
     }
    }
   }

   for(NSManagedObject *object in [request deletedObjects]){
    if(![self _deleteRowForObject:object error:error]){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }
   }

   if(!writeMetadata(DATABASE,[self metadata],error)){
    executeSQL(DATABASE,@"ROLLBACK",NULL);
    return nil;
   }

   if(!executeSQL(DATABASE,@"COMMIT",error)){
    executeSQL(DATABASE,@"ROLLBACK",NULL);
    return nil;
   }

   if(changeCount>0)
    [self _postRemoteChangeNotificationIfEnabled];

   return [NSArray array];
}

/* ------------------------------------------------------------------ */
#pragma mark - Batch requests
/* ------------------------------------------------------------------ */

/* Batch requests execute directly against the database: no
   NSManagedObjects are materialized, no validation or delete rules
   run (beyond the store's own join-table/foreign-key cleanup), and
   loaded contexts are not notified. */

-(NSEntityDescription *)_batchEntityForName:(NSString *)name entity:(NSEntityDescription *)entity error:(NSError **)error {
   if(entity!=nil)
    return entity;

   NSEntityDescription *named=[[[[self persistentStoreCoordinator] managedObjectModel] entitiesByName] objectForKey:name];

   if(named==nil && error!=NULL)
    *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"batch request: no entity named '%@' in this model",name] forKey:NSLocalizedDescriptionKey]];

   return named;
}

/* The object IDs a batch update/delete targets.  The predicate is
   pushed into SQL when it translates exactly; otherwise it is
   evaluated in memory against each row's attribute snapshot. */
-(NSArray *)_batchTargetObjectIDsForEntity:(NSEntityDescription *)entity predicate:(NSPredicate *)predicate includesSubentities:(BOOL)includesSubentities error:(NSError **)error {
   NSMutableArray *bindings=[NSMutableArray array];
   NSString       *whereSQL=nil;
   BOOL            predicateInSQL=YES;

   if(predicate!=nil){
    whereSQL=[self _translatePredicate:predicate entity:entity bindings:bindings];
    predicateInSQL=(whereSQL!=nil);

    if(!predicateInSQL)
     [bindings removeAllObjects];
   }

   NSArray *objectIDs=[self _fetchObjectIDsForEntity:entity includesSubentities:includesSubentities whereSQL:whereSQL bindings:bindings orderBySQL:nil fetchLimit:0 fetchOffset:0 error:error];

   if(objectIDs==nil || predicateInSQL)
    return objectIDs;

   NSMutableArray *result=[NSMutableArray array];

   for(NSManagedObjectID *objectID in objectIDs){
    NSIncrementalStoreNode *node=[self newValuesForObjectWithID:objectID withContext:nil error:error];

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

    NS_DURING
     matches=[predicate evaluateWithObject:row];
    NS_HANDLER
     matches=NO;
    NS_ENDHANDLER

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

     /* YES means "done"; the dictionary from that final call is not
        inserted. */
     if(handler(row))
      break;

     [rows addObject:row];
    }
   }
   else if([request objectsToInsert]!=nil)
    [rows addObjectsFromArray:[request objectsToInsert]];

   NSDictionary *properties=columnPropertiesForEntityChain(entity);

   if(!executeSQL(DATABASE,@"BEGIN",error))
    return nil;

   NSMutableArray *insertedIDs=[NSMutableArray array];
   /* Every row's key at once: a block of the entity's key space. */
   long long       nextKey=([rows count]>0)?[self _reservePrimaryKeys:(long long)[rows count] forEntity:entity error:error]:1;

   if(nextKey==0){
    executeSQL(DATABASE,@"ROLLBACK",NULL);
    return nil;
   }

   for(NSDictionary *row in rows){
    long long primaryKey=nextKey++;

    NSMutableArray *columns=[NSMutableArray arrayWithObjects:@"Z_PK",@"Z_ENT",@"Z_OPT",nil];
    NSMutableArray *placeholders=[NSMutableArray arrayWithObjects:@"?",@"?",@"?",nil];
    NSMutableArray *boundAttributes=[NSMutableArray array];
    NSMutableArray *boundValues=[NSMutableArray array];

    for(NSString *name in [[properties allKeys] sortedArrayUsingSelector:@selector(compare:)]){
     NSPropertyDescription *property=[properties objectForKey:name];

     if(![property isKindOfClass:[NSAttributeDescription class]])
      continue;   /* relationships cannot be batch inserted */
     if([property isKindOfClass:[NSDerivedAttributeDescription class]] && [(NSDerivedAttributeDescription *)property _generatedColumnSourceName]!=nil)
      continue;   /* computed by SQLite */

     id value;

     if(isCompositeLeafKey(name)){
      /* A composite's element, from the composite's dictionary; as for
         a new object, a composite has no value unless given one, its
         elements' defaults notwithstanding. */
      NSRange dot=[name rangeOfString:@"."];
      id      composite=[row objectForKey:[name substringToIndex:dot.location]];

      value=[composite isKindOfClass:[NSDictionary class]]?[composite valueForKeyPath:[name substringFromIndex:NSMaxRange(dot)]]:nil;
     }
     else
      value=[row objectForKey:name];

     if(value==nil && !isCompositeLeafKey(name))
      value=[(NSAttributeDescription *)property defaultValue];
     if(value==nil)
      continue;
     /* Each row a file of its own, as a save would write it. */
     if(attributeStoresExternally(property) && value!=[NSNull null] &&
        (value=[self _storedExternalValue:value error:error])==nil){
      executeSQL(DATABASE,@"ROLLBACK",NULL);
      return nil;
     }

     [columns addObject:[NSString stringWithFormat:@"\"%@\"",columnOf(entity,name)]];
     [placeholders addObject:@"?"];
     [boundAttributes addObject:property];
     [boundValues addObject:value];
    }

    NSString     *sql=[NSString stringWithFormat:@"INSERT INTO \"%@\" (%@) VALUES (%@)",tableNameForEntity(entity),[columns componentsJoinedByString:@", "],[placeholders componentsJoinedByString:@", "]];
    sqlite3_stmt *statement=prepareStatement(DATABASE,sql,error);

    if(statement==NULL){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }

    int index=1;

    sqlite3_bind_int64(statement,index++,primaryKey);
    sqlite3_bind_int64(statement,index++,[self _entityIDForEntity:entity]);
    sqlite3_bind_int64(statement,index++,1);

    NSUInteger i,count=[boundAttributes count];

    for(i=0;i<count;i++){
     id value=[boundValues objectAtIndex:i];

     if(value==[NSNull null])
      sqlite3_bind_null(statement,index++);
     else
      bindAttributeValue(statement,index++,[boundAttributes objectAtIndex:i],value);
    }

    BOOL ok=(sqlite3_step(statement)==SQLITE_DONE);

    sqlite3_finalize(statement);

    if(!ok){
     if(error!=NULL)
      *error=sqliteError(DATABASE,NSPersistentStoreSaveError,[NSString stringWithFormat:@"unable to batch insert into %@",[entity name]]);
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }

    [insertedIDs addObject:[[self newObjectIDForEntity:entity referenceObject:referenceObjectForPrimaryKey(primaryKey)] autorelease]];
   }

   if(_historyTracking && [insertedIDs count]>0){
    long long transactionID=[self _recordHistoryTransactionWithContext:context error:error];

    if(transactionID==0){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }

    for(NSManagedObjectID *objectID in insertedIDs){
     if(![self _recordHistoryChangeInTransaction:transactionID type:NSPersistentHistoryChangeTypeInsert entity:entity primaryKey:[self _primaryKeyOfObjectID:objectID] updatedProperties:nil tombstone:nil error:error]){
      executeSQL(DATABASE,@"ROLLBACK",NULL);
      return nil;
     }
    }
   }

   if(!writeMetadata(DATABASE,[self metadata],error) || !executeSQL(DATABASE,@"COMMIT",error)){
    executeSQL(DATABASE,@"ROLLBACK",NULL);
    return nil;
   }

   if([insertedIDs count]>0)
    [self _postRemoteChangeNotificationIfEnabled];

   switch([request resultType]){
    case NSBatchInsertRequestResultTypeObjectIDs:
     return [[[NSBatchInsertResult alloc] _initWithResult:insertedIDs resultType:NSBatchInsertRequestResultTypeObjectIDs] autorelease];
    case NSBatchInsertRequestResultTypeCount:
     return [[[NSBatchInsertResult alloc] _initWithResult:[NSNumber numberWithUnsignedInteger:[insertedIDs count]] resultType:NSBatchInsertRequestResultTypeCount] autorelease];
    default:
     return [[[NSBatchInsertResult alloc] _initWithResult:[NSNumber numberWithBool:YES] resultType:NSBatchInsertRequestResultTypeStatusOnly] autorelease];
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
   NSMutableArray *assignments=[NSMutableArray arrayWithObject:@"Z_OPT = Z_OPT + 1"];
   NSMutableArray *boundAttributes=[NSMutableArray array];
   NSMutableArray *boundValues=[NSMutableArray array];
   NSDictionary   *updates=[request propertiesToUpdate];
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

    /* Written row by row below: no two rows may share a file. */
    if(attributeStoresExternally(property)){
     [externalUpdates setObject:(value!=nil)?value:(id)[NSNull null] forKey:property];
     continue;
    }

    [assignments addObject:[NSString stringWithFormat:@"\"%@\" = ?",columnOf(entity,name)]];
    [boundAttributes addObject:property];
    [boundValues addObject:(value!=nil)?value:(id)[NSNull null]];
   }

   if(!executeSQL(DATABASE,@"BEGIN",error))
    return nil;

   NSUInteger chunkStart,total=[targetIDs count];

   for(chunkStart=0;chunkStart<total;chunkStart+=500){
    NSRange         range=NSMakeRange(chunkStart,MIN((NSUInteger)500,total-chunkStart));
    NSMutableArray *pks=[NSMutableArray array];

    for(NSManagedObjectID *objectID in [targetIDs subarrayWithRange:range])
     [pks addObject:[NSString stringWithFormat:@"%lld",primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID])]];

    NSString     *sql=[NSString stringWithFormat:@"UPDATE \"%@\" SET %@ WHERE Z_PK IN (%@)",tableNameForEntity(entity),[assignments componentsJoinedByString:@", "],[pks componentsJoinedByString:@", "]];
    sqlite3_stmt *statement=prepareStatement(DATABASE,sql,error);

    if(statement==NULL){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }

    int        index=1;
    NSUInteger i,count=[boundAttributes count];

    for(i=0;i<count;i++){
     id value=[boundValues objectAtIndex:i];

     if(value==[NSNull null])
      sqlite3_bind_null(statement,index++);
     else
      bindAttributeValue(statement,index++,[boundAttributes objectAtIndex:i],value);
    }

    BOOL ok=(sqlite3_step(statement)==SQLITE_DONE);

    sqlite3_finalize(statement);

    if(!ok){
     if(error!=NULL)
      *error=sqliteError(DATABASE,NSPersistentStoreSaveError,[NSString stringWithFormat:@"unable to batch update %@",[entity name]]);
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }

    /* The external values: the chunk's files go when the request
       succeeds, and each row is given the value - a file of its own. */
    for(NSAttributeDescription *attribute in externalUpdates){
     id        value=[externalUpdates objectForKey:attribute];
     NSString *where=[NSString stringWithFormat:@"Z_PK IN (%@)",[pks componentsJoinedByString:@", "]];

     if(![self _releaseExternalDataOfAttributes:[NSArray arrayWithObject:attribute] entity:entity where:where bindings:nil error:error]){
      executeSQL(DATABASE,@"ROLLBACK",NULL);
      return nil;
     }
     for(NSString *pk in pks){
      NSData       *stored=(value==[NSNull null])?nil:[self _storedExternalValue:value error:error];
      sqlite3_stmt *update;

      if(value!=[NSNull null] && stored==nil){
       executeSQL(DATABASE,@"ROLLBACK",NULL);
       return nil;
      }
      update=prepareStatement(DATABASE,[NSString stringWithFormat:@"UPDATE \"%@\" SET \"%@\" = ? WHERE Z_PK = %@",tableNameForEntity(entity),columnOfProperty(attribute),pk],error);
      if(update==NULL){
       executeSQL(DATABASE,@"ROLLBACK",NULL);
       return nil;
      }
      if(stored==nil)
       sqlite3_bind_null(update,1);
      else
       sqlite3_bind_blob(update,1,[stored bytes],(int)[stored length],SQLITE_TRANSIENT);
      ok=(sqlite3_step(update)==SQLITE_DONE);
      sqlite3_finalize(update);
      if(!ok){
       if(error!=NULL)
        *error=sqliteError(DATABASE,NSPersistentStoreSaveError,[NSString stringWithFormat:@"unable to batch update %@",[entity name]]);
       executeSQL(DATABASE,@"ROLLBACK",NULL);
       return nil;
      }
     }
    }
   }

   if(_historyTracking && total>0){
    NSMutableArray *names=[NSMutableArray array];

    for(id key in updates)
     [names addObject:[key isKindOfClass:[NSPropertyDescription class]]?[(NSPropertyDescription *)key name]:(NSString *)key];
    [names sortUsingSelector:@selector(compare:)];

    NSString *updatedProperties=([names count]>0)?[names componentsJoinedByString:@","]:nil;
    long long transactionID=[self _recordHistoryTransactionWithContext:context error:error];

    if(transactionID==0){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }

    for(NSManagedObjectID *objectID in targetIDs){
     if(![self _recordHistoryChangeInTransaction:transactionID type:NSPersistentHistoryChangeTypeUpdate entity:[objectID entity] primaryKey:[self _primaryKeyOfObjectID:objectID] updatedProperties:updatedProperties tombstone:nil error:error]){
      executeSQL(DATABASE,@"ROLLBACK",NULL);
      return nil;
     }
    }
   }

   if(!writeMetadata(DATABASE,[self metadata],error) || !executeSQL(DATABASE,@"COMMIT",error)){
    executeSQL(DATABASE,@"ROLLBACK",NULL);
    return nil;
   }

   if(total>0)
    [self _postRemoteChangeNotificationIfEnabled];

   switch([request resultType]){
    case NSUpdatedObjectIDsResultType:
     return [[[NSBatchUpdateResult alloc] _initWithResult:targetIDs resultType:NSUpdatedObjectIDsResultType] autorelease];
    case NSUpdatedObjectsCountResultType:
     return [[[NSBatchUpdateResult alloc] _initWithResult:[NSNumber numberWithUnsignedInteger:total] resultType:NSUpdatedObjectsCountResultType] autorelease];
    default:
     return [[[NSBatchUpdateResult alloc] _initWithResult:[NSNumber numberWithBool:YES] resultType:NSStatusOnlyResultType] autorelease];
   }
}

-(id)_executeBatchDeleteRequest:(NSBatchDeleteRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   NSArray *explicitIDs=[request _objectIDsToDelete];
   NSArray *targetIDs=nil;

   if(explicitIDs!=nil){
    /* Keep only IDs whose rows actually exist in this store. */
    NSMutableArray *existing=[NSMutableArray array];

    for(NSManagedObjectID *objectID in explicitIDs){
     if([objectID isTemporaryID])
      continue;

     long long primaryKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID]);

     if([self _entityIDOfRowWithPrimaryKey:primaryKey inTable:tableNameForEntity([objectID entity])]!=0)
      [existing addObject:objectID];
    }

    targetIDs=existing;
   }
   else {
    NSFetchRequest      *fetch=[request fetchRequest];
    NSEntityDescription *entity=[fetch _entityIfResolved];

    if(entity==nil){
     if(error!=NULL)
      *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:@"batch delete: the fetch request has no entity" forKey:NSLocalizedDescriptionKey]];
     return nil;
    }

    targetIDs=[self _batchTargetObjectIDsForEntity:entity predicate:[fetch predicate] includesSubentities:[fetch includesSubentities] error:error];

    if(targetIDs==nil)
     return nil;
   }

   if(!executeSQL(DATABASE,@"BEGIN",error))
    return nil;

   /* History records first: a deletion's tombstone reads the row's
      current values, which are gone once the row is. */
   if(_historyTracking && [targetIDs count]>0){
    long long transactionID=[self _recordHistoryTransactionWithContext:context error:error];

    if(transactionID==0){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }

    for(NSManagedObjectID *objectID in targetIDs){
     NSEntityDescription *entity=[objectID entity];
     NSData              *tombstone=nil;
     BOOL                 wantsTombstone=NO;

     for(NSAttributeDescription *attribute in [[entity attributesByName] allValues])
      if([attribute preservesValueInHistoryOnDeletion]){
       wantsTombstone=YES;
       break;
      }

     if(wantsTombstone){
      NSIncrementalStoreNode *node=[self newValuesForObjectWithID:objectID withContext:nil error:NULL];

      if(node!=nil){
       NSMutableDictionary *values=[NSMutableDictionary dictionary];
       NSDictionary        *attributes=[entity attributesByName];

       for(NSString *name in attributes){
        id value=[node valueForPropertyDescription:[attributes objectForKey:name]];

        if(value!=nil && value!=[NSNull null])
         [values setObject:value forKey:name];
       }
       [node release];

       tombstone=[self _tombstoneForEntity:entity values:values];
      }
     }

     if(![self _recordHistoryChangeInTransaction:transactionID type:NSPersistentHistoryChangeTypeDelete entity:entity primaryKey:[self _primaryKeyOfObjectID:objectID] updatedProperties:nil tombstone:tombstone error:error]){
      executeSQL(DATABASE,@"ROLLBACK",NULL);
      return nil;
     }
    }
   }

   for(NSManagedObjectID *objectID in targetIDs){
    if(![self _deleteRowWithEntity:[objectID entity] primaryKey:primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID]) error:error]){
     executeSQL(DATABASE,@"ROLLBACK",NULL);
     return nil;
    }
   }

   if(!writeMetadata(DATABASE,[self metadata],error) || !executeSQL(DATABASE,@"COMMIT",error)){
    executeSQL(DATABASE,@"ROLLBACK",NULL);
    return nil;
   }

   if([targetIDs count]>0)
    [self _postRemoteChangeNotificationIfEnabled];

   switch([request resultType]){
    case NSBatchDeleteResultTypeObjectIDs:
     return [[[NSBatchDeleteResult alloc] _initWithResult:targetIDs resultType:NSBatchDeleteResultTypeObjectIDs] autorelease];
    case NSBatchDeleteResultTypeCount:
     return [[[NSBatchDeleteResult alloc] _initWithResult:[NSNumber numberWithUnsignedInteger:[targetIDs count]] resultType:NSBatchDeleteResultTypeCount] autorelease];
    default:
     return [[[NSBatchDeleteResult alloc] _initWithResult:[NSNumber numberWithBool:YES] resultType:NSBatchDeleteResultTypeStatusOnly] autorelease];
   }
}

/* ------------------------------------------------------------------ */
#pragma mark - History requests
/* ------------------------------------------------------------------ */

/* Both anchor directions are exclusive (verified on macOS): a fetch
   "after" an anchor returns strictly newer transactions, and a purge
   "before" an anchor removes strictly older ones - the anchor's own
   transaction survives the purge, even though an "after" fetch does
   not return it either. */
-(id)_executeHistoryRequest:(NSPersistentHistoryChangeRequest *)request error:(NSError **)error {
   if(!_historyTracking){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:@"Persistent history tracking is not enabled on this store (NSPersistentHistoryTrackingKey)." forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   /* Resolve the anchor to either a transaction number or a timestamp. */
   long long anchorNumber=0;
   NSDate   *anchorDate=[request _anchorDate];
   BOOL      byDate=(anchorDate!=nil);

   if(!byDate){
    if([request _anchorTransactionNumber]>=0)
     anchorNumber=[request _anchorTransactionNumber];
    else if([request _anchorToken]!=nil)
     anchorNumber=[[request _anchorToken] _transactionNumberForStoreIdentifier:[self identifier]];
   }

   /* A token whose transaction has been purged is expired: the history it
      names is gone, so the consumer cannot be told what it missed and has
      to start again.  Arbitrated on macOS, where a purge through
      transaction 4 expires the tokens at 1, 2 and 3 and leaves the one at
      4 - that is, a token is expired exactly when it stands below the
      oldest transaction the store still has. */
   if(!byDate && [request _anchorToken]!=nil && anchorNumber>0 && ![request _isPurge]){
    long long     oldest=0;
    sqlite3_stmt *statement=prepareStatement(DATABASE,@"SELECT COALESCE(MIN(Z_PK), 0) FROM Z_ATRANSACTION",error);

    if(statement==NULL)
     return nil;
    if(sqlite3_step(statement)==SQLITE_ROW)
     oldest=sqlite3_column_int64(statement,0);
    sqlite3_finalize(statement);

    if(anchorNumber<oldest || oldest==0){
     if(error!=NULL){
      NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];

      [userInfo setObject:[NSString stringWithFormat:@"Persistent History Token is expired for store at %@",[self URL]] forKey:@"message"];
      [userInfo setObject:[NSString stringWithFormat:@"Persistent History Token is expired for store at %@",[self URL]] forKey:NSLocalizedDescriptionKey];
      if([self identifier]!=nil)
       [userInfo setObject:[self identifier] forKey:NSStoreUUIDKey];
      if([[self URL] path]!=nil)
       [userInfo setObject:[[self URL] path] forKey:NSFilePathErrorKey];

      *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentHistoryTokenExpiredError userInfo:userInfo];
     }
     return nil;
    }
   }

   if([request _isPurge]){
    NSString *transactionCondition=byDate?
        [NSString stringWithFormat:@"ZTIMESTAMP < %f",[anchorDate timeIntervalSinceReferenceDate]]:
        [NSString stringWithFormat:@"Z_PK < %lld",anchorNumber];

    if(!executeSQL(DATABASE,[NSString stringWithFormat:@"DELETE FROM Z_ACHANGE WHERE ZTRANSACTIONID IN (SELECT Z_PK FROM Z_ATRANSACTION WHERE %@)",transactionCondition],error))
     return nil;
    if(!executeSQL(DATABASE,[NSString stringWithFormat:@"DELETE FROM Z_ATRANSACTION WHERE %@",transactionCondition],error))
     return nil;

    return [[[NSPersistentHistoryResult alloc] _initWithResult:[NSNumber numberWithBool:YES] resultType:NSPersistentHistoryResultTypeStatusOnly] autorelease];
   }

   /* The predicate-filtered flavor: the attached fetch request names
      one of the two synthetic history entities, and its predicate is
      evaluated in memory against the materialized transaction/change
      objects (their accessors are the entity's property names, so KVC
      resolves the key paths exactly).  History stays small when
      applications purge, so nothing here is worth pushing into SQL. */
   NSFetchRequest      *filter=[request fetchRequest];
   BOOL                 filtersTransactions=NO,filtersChanges=NO;

   if(filter!=nil){
    NSEntityDescription *filterEntity=[filter _entityIfResolved];

    if(filterEntity==[NSPersistentHistoryTransaction entityDescription])
     filtersTransactions=YES;
    else if(filterEntity==[NSPersistentHistoryChange entityDescription])
     filtersChanges=YES;
    else {
     if(error!=NULL)
      *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:@"fetchHistoryWithFetchRequest: requires a fetch request built on +[NSPersistentHistoryTransaction entityDescription] or +[NSPersistentHistoryChange entityDescription]." forKey:NSLocalizedDescriptionKey]];
     return nil;
    }

    /* Arbitrated on macOS: sort descriptors on a history fetch raise
       there for every public keypath (Apple resolves them against its
       internal TRANSACTION entity, whose attribute names differ from
       the public accessors - transactionNumber and timestamp both
       throw "keypath not found").  Raise the same way, so code cannot
       come to rely on an ordering Apple refuses to provide; results
       come back in transaction order. */
    if([[filter sortDescriptors] count]>0)
     [NSException raise:NSInvalidArgumentException
                 format:@"keypath %@ not found in entity TRANSACTION (history fetch requests do not support sort descriptors, matching Apple CoreData)",[[[filter sortDescriptors] objectAtIndex:0] key]];
   }

   NSPersistentHistoryResultType resultType=[request resultType];
   NSString *transactionCondition=byDate?
       [NSString stringWithFormat:@"ZTIMESTAMP > %f",[anchorDate timeIntervalSinceReferenceDate]]:
       [NSString stringWithFormat:@"Z_PK > %lld",anchorNumber];
   sqlite3_stmt *statement=prepareStatement(DATABASE,[NSString stringWithFormat:@"SELECT Z_PK, ZTIMESTAMP, ZAUTHOR, ZCONTEXTNAME, ZPROCESSID, ZBUNDLEID FROM Z_ATRANSACTION WHERE %@ ORDER BY Z_PK",transactionCondition],error);

   if(statement==NULL)
    return nil;

   NSMutableArray *transactions=[NSMutableArray array];

   while(sqlite3_step(statement)==SQLITE_ROW){
    long long            number=sqlite3_column_int64(statement,0);
    NSDate              *timestamp=[NSDate dateWithTimeIntervalSinceReferenceDate:sqlite3_column_double(statement,1)];
    const unsigned char *author=sqlite3_column_text(statement,2);
    const unsigned char *contextName=sqlite3_column_text(statement,3);
    const unsigned char *processID=sqlite3_column_text(statement,4);
    const unsigned char *bundleID=sqlite3_column_text(statement,5);
    NSPersistentHistoryTransaction *transaction=[[[NSPersistentHistoryTransaction alloc]
        _initWithNumber:number
              timestamp:timestamp
                 author:(author!=NULL)?[NSString stringWithUTF8String:(const char *)author]:nil
            contextName:(contextName!=NULL)?[NSString stringWithUTF8String:(const char *)contextName]:nil
              processID:(processID!=NULL)?[NSString stringWithUTF8String:(const char *)processID]:nil
               bundleID:(bundleID!=NULL)?[NSString stringWithUTF8String:(const char *)bundleID]:nil
                storeID:[self identifier]
                changes:nil] autorelease];

    [transactions addObject:transaction];
   }
   sqlite3_finalize(statement);

   /* A transaction-entity predicate keeps whole transactions. */
   if(filtersTransactions && [filter predicate]!=nil)
    transactions=[[[transactions filteredArrayUsingPredicate:[filter predicate]] mutableCopy] autorelease];

   /* Changes are needed for the changes-shaped results - and to
      evaluate a change-entity predicate whatever the result type,
      since a transaction whose changes all fail it is dropped. */
   BOOL wantsChanges=filtersChanges ||
       (resultType==NSPersistentHistoryResultTypeTransactionsAndChanges ||
        resultType==NSPersistentHistoryResultTypeChangesOnly ||
        resultType==NSPersistentHistoryResultTypeObjectIDs);

   NSDictionary   *entitiesByName=[[[self persistentStoreCoordinator] managedObjectModel] entitiesByName];
   NSMutableArray *keptTransactions=wantsChanges?[NSMutableArray array]:(NSMutableArray *)transactions;
   NSMutableArray *allChanges=[NSMutableArray array];
   NSMutableArray *allObjectIDs=[NSMutableArray array];

   if(wantsChanges)
   for(NSPersistentHistoryTransaction *transaction in transactions){
    sqlite3_stmt *changeStatement=prepareStatement(DATABASE,@"SELECT Z_PK, ZCHANGETYPE, ZENTITY, ZENTITYPK, ZUPDATEDPROPERTIES, ZTOMBSTONE FROM Z_ACHANGE WHERE ZTRANSACTIONID = ? ORDER BY Z_PK",error);

    if(changeStatement==NULL)
     return nil;

    sqlite3_bind_int64(changeStatement,1,[transaction transactionNumber]);

    NSMutableArray *changes=[NSMutableArray array];

    while(sqlite3_step(changeStatement)==SQLITE_ROW){
     long long            changeID=sqlite3_column_int64(changeStatement,0);
     int                  changeType=sqlite3_column_int(changeStatement,1);
     const unsigned char *entityName=sqlite3_column_text(changeStatement,2);
     long long            primaryKey=sqlite3_column_int64(changeStatement,3);
     const unsigned char *updatedNames=sqlite3_column_text(changeStatement,4);
     NSEntityDescription *entity=(entityName!=NULL)?[entitiesByName objectForKey:[NSString stringWithUTF8String:(const char *)entityName]]:nil;

     if(entity==nil)
      continue;   /* recorded against an entity the current model lacks */

     NSManagedObjectID *objectID=[[self newObjectIDForEntity:entity referenceObject:referenceObjectForPrimaryKey(primaryKey)] autorelease];
     NSMutableSet      *updatedProperties=nil;

     if(updatedNames!=NULL){
      NSDictionary *propertiesByName=[entity propertiesByName];

      updatedProperties=[NSMutableSet set];
      for(NSString *name in [[NSString stringWithUTF8String:(const char *)updatedNames] componentsSeparatedByString:@","]){
       NSPropertyDescription *property=[propertiesByName objectForKey:name];

       if(property!=nil)
        [updatedProperties addObject:property];
      }
     }

     NSDictionary *tombstone=nil;

     if(sqlite3_column_type(changeStatement,5)==SQLITE_BLOB){
      const void *bytes=sqlite3_column_blob(changeStatement,5);
      int         length=sqlite3_column_bytes(changeStatement,5);

      if(bytes!=NULL && length>0){
       NSData *data=[NSData dataWithBytes:bytes length:length];

       tombstone=[NSPersistentHistoryChange tombstoneWithData:data];
      }
     }

     NSPersistentHistoryChange *change=[[[NSPersistentHistoryChange alloc] _initWithChangeID:changeID type:changeType objectID:objectID updatedProperties:updatedProperties tombstone:tombstone] autorelease];

     /* A change-entity predicate keeps individual changes. */
     if(filtersChanges && [filter predicate]!=nil &&
        ![[filter predicate] evaluateWithObject:change])
      continue;

     [changes addObject:change];
     [allObjectIDs addObject:objectID];
    }
    sqlite3_finalize(changeStatement);

    /* A change-filtered transaction with nothing left is dropped. */
    if(filtersChanges && [changes count]==0)
     continue;

    /* Only a transactions-shaped result ties changes to their
       transaction: the back-pointer is unretained, so a flat changes
       result (which does not keep the transactions alive) leaves it
       nil.  A Change-entity fetch request always answers flat changes,
       whatever the result type. */
    if(resultType==NSPersistentHistoryResultTypeTransactionsAndChanges && !filtersChanges)
     [transaction _setChanges:changes];
    [allChanges addObjectsFromArray:changes];
    [keptTransactions addObject:transaction];
   }

   /* A Change-entity fetch request answers the matching changes
      themselves, not transactions (arbitrated on macOS, where the
      result held _NSPersistentHistoryChange objects). */
   BOOL flatChanges=filtersChanges || (resultType==NSPersistentHistoryResultTypeChangesOnly);

   /* The fetch request's limit/offset apply to the result's top-level
      collection: the flat changes for a changes-shaped result, the
      transactions otherwise.  (Sort descriptors were rejected above.) */
   if(filter!=nil){
    NSMutableArray *topLevel=flatChanges?allChanges:keptTransactions;

    NSUInteger offset=[filter fetchOffset];
    NSUInteger limit=[filter fetchLimit];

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
     return [[[NSPersistentHistoryResult alloc] _initWithResult:[NSNumber numberWithBool:YES] resultType:resultType] autorelease];
    case NSPersistentHistoryResultTypeCount:
     return [[[NSPersistentHistoryResult alloc] _initWithResult:[NSNumber numberWithUnsignedInteger:flatChanges?[allChanges count]:[keptTransactions count]] resultType:resultType] autorelease];
    case NSPersistentHistoryResultTypeObjectIDs:
     return [[[NSPersistentHistoryResult alloc] _initWithResult:allObjectIDs resultType:resultType] autorelease];
    case NSPersistentHistoryResultTypeChangesOnly:
     return [[[NSPersistentHistoryResult alloc] _initWithResult:allChanges resultType:resultType] autorelease];
    case NSPersistentHistoryResultTypeTransactionsOnly:
     return [[[NSPersistentHistoryResult alloc] _initWithResult:keptTransactions resultType:resultType] autorelease];
    default:
     return [[[NSPersistentHistoryResult alloc] _initWithResult:flatChanges?allChanges:keptTransactions resultType:NSPersistentHistoryResultTypeTransactionsAndChanges] autorelease];
   }
}

-(id)executeRequest:(NSPersistentStoreRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   if([request requestType]==NSFetchRequestType)
    return [self _executeFetchRequest:(NSFetchRequest *)request withContext:context error:error];

   /* A write: rows read before it may be old now. */
   _writeGeneration++;

   if(_externalDataWritten==nil){
    _externalDataWritten=[[NSMutableArray alloc] init];
    _externalDataReleased=[[NSMutableArray alloc] init];
   }

   id result=[self _executeWriteRequest:request withContext:context error:error];

   [self _finishExternalDataOfRequestSucceeding:(result!=nil)];
   if(result!=nil && [request requestType]==NSSaveRequestType)
    [self _givePagesBackAfterSave];
   return result;
}

/* The single integer a pragma answers, or -1. */
static long long pragmaValue(sqlite3 *database,NSString *pragma){
   sqlite3_stmt *statement=prepareStatement(database,pragma,NULL);
   long long     value=-1;

   if(statement!=NULL && sqlite3_step(statement)==SQLITE_ROW)
    value=sqlite3_column_int64(statement,0);
   if(statement!=NULL)
    sqlite3_finalize(statement);
   return value;
}

/* Apple's store, after a save, now and then gives back pages the file
   no longer uses (its files are made with incremental auto-vacuum): it
   looks on the first save after it is opened and on every eleventh after
   that.  Read from its post-save maintenance on macOS: nothing is done
   while under 8192 pages are free and over 85% of the file is in use;
   otherwise, with under 40% in use, all the free pages are given back
   but as many as are in use, and else a fifth of them. */
-(void)_givePagesBackAfterSave {
   if(_savesBeforeMaintenance>0){
    _savesBeforeMaintenance--;
    return;
   }
   _savesBeforeMaintenance=10;

   long long pages=pragmaValue(DATABASE,@"PRAGMA page_count");
   long long free=pragmaValue(DATABASE,@"PRAGMA freelist_count");

   if(pages<=0 || free<=0)
    return;

   long long used=pages-free;
   double    inUse=(double)used/(double)pages;

   if(free<8192 && inUse>0.85)
    return;

   long long toFree=(inUse<0.4)?free-used:free/5;

   if(toFree>0)
    executeSQL(DATABASE,[NSString stringWithFormat:@"PRAGMA incremental_vacuum(%lld)",toFree],NULL);
}

-(id)_executeWriteRequest:(NSPersistentStoreRequest *)request withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   if([request requestType]==NSSaveRequestType)
    return [self _executeSaveRequest:(NSSaveChangesRequest *)request withContext:context error:error];

   if([request requestType]==NSBatchInsertRequestType)
    return [self _executeBatchInsertRequest:(NSBatchInsertRequest *)request withContext:context error:error];

   if([request requestType]==NSBatchUpdateRequestType)
    return [self _executeBatchUpdateRequest:(NSBatchUpdateRequest *)request withContext:context error:error];

   if([request requestType]==NSBatchDeleteRequestType)
    return [self _executeBatchDeleteRequest:(NSBatchDeleteRequest *)request withContext:context error:error];

   if([request requestType]==NSPersistentHistoryRequestType)
    return [self _executeHistoryRequest:(NSPersistentHistoryChangeRequest *)request error:error];

   if(error!=NULL)
    *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:@"Unsupported request type" forKey:NSLocalizedDescriptionKey]];

   return nil;
}

/* ------------------------------------------------------------------ */
#pragma mark - External binary data
/* ------------------------------------------------------------------ */

-(NSString *)_externalDataDirectory {
   return [CDSQLiteSupportDirectoryForStoreURL([self URL]) stringByAppendingPathComponent:@"_EXTERNAL_DATA"];
}

/* Where the external values are kept: what the options name, or files
   beside the store, as Apple keeps them. */
-(id<CDExternalDataStore>)_externalDataStore {
   if(_externalDataStore==nil){
    id given=[[self options] objectForKey:CDExternalDataStoreOption];

    _externalDataStore=[given conformsToProtocol:@protocol(CDExternalDataStore)]
       ?[given retain]
       :[[CDFileExternalDataStore alloc] initWithDirectory:[self _externalDataDirectory]];
   }
   return _externalDataStore;
}

/* What is stored for value of an attribute that allows external storage:
   the bytes inline, or the name they are kept under elsewhere. */
-(NSData *)_storedExternalValue:(NSData *)value error:(NSError **)error {
   NSMutableData          *stored;
   uint8_t                 marker;
   id<CDExternalDataStore> external=[self _externalDataStore];

   if([value length]<=CDExternalDataThreshold){
    marker=CDExternalMarkerInline;
    stored=[NSMutableData dataWithCapacity:[value length]+1];
    [stored appendBytes:&marker length:1];
    [stored appendData:value];
    return stored;
   }

   NSString *name=[[NSUUID UUID] UUIDString];

   /* A value read from this store, given to another row, is a copy of
      what is kept: its bytes need not be read for it. */
   if([value conformsToProtocol:@protocol(CDExternalDataReference)] &&
      [(id<CDExternalDataReference>)value externalDataStore]==external &&
      [external respondsToSelector:@selector(copyDataNamed:toName:error:)]){
    if(![external copyDataNamed:[(id<CDExternalDataReference>)value externalDataName] toName:name error:error])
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

/* The value stored bytes stand for: one kept elsewhere is fetched only
   when its bytes are first needed, where the external data store can.
   Bytes with no marker are a value stored before the attribute allowed
   external storage. */
-(NSData *)_valueOfStoredExternalBytes:(const void *)bytes length:(NSUInteger)length {
   NSString *name=externalReferenceName(bytes,length);

   if(name!=nil)
    return [[self _externalDataStore] dataNamed:name];
   if(length>0 && ((const uint8_t *)bytes)[0]==CDExternalMarkerInline)
    return [NSData dataWithBytes:(const uint8_t *)bytes+1 length:length-1];
   return [NSData dataWithBytes:bytes length:length];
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

/* The files of the rows of entity's table that whereSQL picks, to be
   taken away when the request succeeds: the rows are being deleted, or
   these values written over. */
-(BOOL)_releaseExternalDataOfAttributes:(NSArray *)attributes entity:(NSEntityDescription *)entity where:(NSString *)whereSQL bindings:(NSArray *)bindings error:(NSError **)error {
   if([attributes count]==0)
    return YES;

   NSMutableArray *columns=[NSMutableArray array];

   for(NSAttributeDescription *attribute in attributes)
    [columns addObject:[NSString stringWithFormat:@"\"%@\"",columnOfProperty(attribute)]];

   NSString     *sql=[NSString stringWithFormat:@"SELECT %@ FROM \"%@\" WHERE %@",[columns componentsJoinedByString:@", "],tableNameForEntity(entity),whereSQL];
   sqlite3_stmt *statement=prepareStatement(DATABASE,sql,error);
   int           parameterIndex=1;

   if(statement==NULL)
    return NO;
   for(NSDictionary *binding in bindings)
    bindPredicateValue(statement,parameterIndex++,binding);

   while(sqlite3_step(statement)==SQLITE_ROW){
    int column;

    for(column=0;column<(int)[columns count];column++){
     NSString *name=externalReferenceName(sqlite3_column_blob(statement,column),sqlite3_column_bytes(statement,column));

     if(name!=nil)
      [_externalDataReleased addObject:name];
    }
   }
   sqlite3_finalize(statement);
   return YES;
}

/* After a write request: the values it wrote go if it failed, and those
   it let go of go if it succeeded. */
-(void)_finishExternalDataOfRequestSucceeding:(BOOL)succeeded {
   NSArray *names=succeeded?_externalDataReleased:_externalDataWritten;

   if([names count]>0){
    id<CDExternalDataStore> external=[self _externalDataStore];

    for(NSString *name in names)
     [external removeDataNamed:name error:NULL];
   }
   [_externalDataWritten removeAllObjects];
   [_externalDataReleased removeAllObjects];
}

/* ------------------------------------------------------------------ */
#pragma mark - Faulting
/* ------------------------------------------------------------------ */

/* The Z_ENT of the row with the given primary key in the given root
   table, or 0 when the row does not exist. */
-(long long)_entityIDOfRowWithPrimaryKey:(long long)primaryKey inTable:(NSString *)table {
   NSString     *sql=[NSString stringWithFormat:@"SELECT Z_ENT FROM \"%@\" WHERE Z_PK = %lld",table,primaryKey];
   sqlite3_stmt *statement=prepareStatement(DATABASE,sql,NULL);
   long long     result=0;

   if(statement==NULL)
    return 0;

   if(sqlite3_step(statement)==SQLITE_ROW)
    result=sqlite3_column_int64(statement,0);

   sqlite3_finalize(statement);

   return result;
}

/* Object ID for a foreign key pointing into the table of
   declaredDestination, resolving the row's concrete (sub)entity. */
-(NSManagedObjectID *)_objectIDForPrimaryKey:(long long)primaryKey declaredDestination:(NSEntityDescription *)declaredDestination {
   long long            entityID=[self _entityIDOfRowWithPrimaryKey:primaryKey inTable:tableNameForEntity(declaredDestination)];
   NSEntityDescription *entity=(entityID!=0)?[self _entityForEntityID:entityID]:nil;

   if(entity==nil)
    entity=declaredDestination;

   return [[self newObjectIDForEntity:entity referenceObject:referenceObjectForPrimaryKey(primaryKey)] autorelease];
}

/* The names of an entity's row columns a node has (attributes and
   to-ones, a composite's elements by their key paths), in the order they
   are selected after Z_OPT; properties as columnPropertiesForEntityChain
   has them. */
static NSArray *rowNamesOfEntity(NSDictionary *properties){
   NSMutableArray *names=[NSMutableArray array];

   for(NSString *name in [[properties allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    NSPropertyDescription *property=[properties objectForKey:name];

    if([property isKindOfClass:[NSAttributeDescription class]] ||
       ([property isKindOfClass:[NSRelationshipDescription class]] && ![(NSRelationshipDescription *)property isToMany]))
     [names addObject:name];
   }
   return names;
}

/* A row's node: Z_OPT in column first, then names' columns (+1, retained). */
-(NSIncrementalStoreNode *)_newNodeForObjectID:(NSManagedObjectID *)objectID statement:(sqlite3_stmt *)statement first:(int)first
                                         names:(NSArray *)names properties:(NSDictionary *)properties {
   uint64_t             version=(uint64_t)sqlite3_column_int64(statement,first);
   NSMutableDictionary *values=[NSMutableDictionary dictionary];
   NSUInteger           i,count=[names count];
   BOOL                 composites=NO;

   for(i=0;i<count;i++){
    NSString              *name=[names objectAtIndex:i];
    NSPropertyDescription *property=[properties objectForKey:name];
    int                    column=first+(int)(i+1);

    if([property isKindOfClass:[NSAttributeDescription class]]){
     id value;

     if(attributeStoresExternally(property) && !isCompositeLeafKey(name) && sqlite3_column_type(statement,column)!=SQLITE_NULL)
      value=[self _valueOfStoredExternalBytes:sqlite3_column_blob(statement,column) length:sqlite3_column_bytes(statement,column)];
     else
      value=attributeValueFromColumn(statement,column,(NSAttributeDescription *)property);

     if(value==nil)
      ;
     else if(isCompositeLeafKey(name)){
      setCompositeLeafValue(values,name,value);
      composites=YES;
     }
     else
      [values setObject:value forKey:name];
    }
    else if(sqlite3_column_type(statement,column)==SQLITE_NULL)
     [values setObject:[NSNull null] forKey:name];   /* none, not unknown */
    else {
     long long foreignKey=sqlite3_column_int64(statement,column);

     [values setObject:[self _objectIDForPrimaryKey:foreignKey declaredDestination:[(NSRelationshipDescription *)property destinationEntity]] forKey:name];
    }
   }

   /* A composite whose elements are all NULL has no dictionary: nil, as
      Apple's reads it. */
   if(composites)
    for(NSString *name in [values allKeys])
     if([properties objectForKey:name]==nil)
      [values setObject:immutableCompositeValue([values objectForKey:name]) forKey:name];

   return [[NSIncrementalStoreNode alloc] initWithObjectID:objectID withValues:values version:version];
}

/* The rows of objects a fetch found, by object ID, read in a query a few
   hundred at a time, for the objects' first reads.  Without it each
   object's row was a query of its own when it was first read: a list of
   20,000 objects, 20,000 queries. */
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
    NSArray             *names=rowNamesOfEntity(properties);
    NSMutableArray      *selectColumns=[NSMutableArray arrayWithObjects:@"Z_PK",@"Z_OPT",nil];
    NSMutableDictionary *byKey=[NSMutableDictionary dictionary];

    for(NSString *name in names)
     [selectColumns addObject:[NSString stringWithFormat:@"\"%@\"",columnOf(entity,name)]];
    for(NSManagedObjectID *objectID in ids)
     [byKey setObject:objectID forKey:[NSNumber numberWithLongLong:primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID])]];

    NSArray   *keys=[byKey allKeys];
    NSUInteger at;

    for(at=0;at<[keys count];at+=500){
     NSAutoreleasePool *pool=[NSAutoreleasePool new];
     NSArray           *chunk=[keys subarrayWithRange:NSMakeRange(at,MIN((NSUInteger)500,[keys count]-at))];
     NSString          *sql=[NSString stringWithFormat:@"SELECT %@ FROM \"%@\" WHERE Z_PK IN (%@)",[selectColumns componentsJoinedByString:@", "],
                                                       tableNameForEntity(entity),[chunk componentsJoinedByString:@", "]];
     sqlite3_stmt      *statement=prepareStatement(DATABASE,sql,NULL);

     while(statement!=NULL && sqlite3_step(statement)==SQLITE_ROW){
      NSManagedObjectID      *objectID=[byKey objectForKey:[NSNumber numberWithLongLong:sqlite3_column_int64(statement,0)]];
      NSIncrementalStoreNode *node;

      if(objectID==nil)
       continue;
      node=[self _newNodeForObjectID:objectID statement:statement first:1 names:names properties:properties];
      [rows setObject:node forKey:objectID];
      [node release];
     }
     if(statement!=NULL)
      sqlite3_finalize(statement);
     [pool release];
    }
   }
   return rows;
}

-(unsigned long long)_writeGeneration {
   return _writeGeneration;
}

-(NSIncrementalStoreNode *)newValuesForObjectWithID:(NSManagedObjectID *)objectID withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   NSEntityDescription *entity=[objectID entity];
   NSDictionary        *properties=columnPropertiesForEntityChain(entity);
   long long            primaryKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID]);
   NSArray             *names=rowNamesOfEntity(properties);
   NSMutableArray      *selectColumns=[NSMutableArray arrayWithObject:@"Z_OPT"];

   for(NSString *name in names)
    [selectColumns addObject:[NSString stringWithFormat:@"\"%@\"",columnOf(entity,name)]];

   NSString     *sql=[NSString stringWithFormat:@"SELECT %@ FROM \"%@\" WHERE Z_PK = %lld",[selectColumns componentsJoinedByString:@", "],tableNameForEntity(entity),primaryKey];
   sqlite3_stmt *statement=prepareStatement(DATABASE,sql,error);

   if(statement==NULL)
    return nil;

   if(sqlite3_step(statement)!=SQLITE_ROW){
    sqlite3_finalize(statement);
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSManagedObjectReferentialIntegrityError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"CoreData could not fulfill a fault for %@",objectID] forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   NSIncrementalStoreNode *node=[self _newNodeForObjectID:objectID statement:statement first:0 names:names properties:properties];

   sqlite3_finalize(statement);
   return node;
}

-(id)newValueForRelationship:(NSRelationshipDescription *)relationship forObjectWithID:(NSManagedObjectID *)objectID withContext:(NSManagedObjectContext *)context error:(NSError **)error {
   long long            primaryKey=primaryKeyFromReferenceObject([self referenceObjectForObjectID:objectID]);
   NSEntityDescription *destination=[relationship destinationEntity];

   if(![relationship isToMany]){
    NSString     *sql=[NSString stringWithFormat:@"SELECT \"%@\" FROM \"%@\" WHERE Z_PK = %lld",columnOf([objectID entity],[relationship name]),tableNameForEntity([objectID entity]),primaryKey];
    sqlite3_stmt *statement=prepareStatement(DATABASE,sql,error);

    if(statement==NULL)
     return nil;

    id result=[NSNull null];

    if(sqlite3_step(statement)==SQLITE_ROW && sqlite3_column_type(statement,0)!=SQLITE_NULL)
     result=[self _objectIDForPrimaryKey:sqlite3_column_int64(statement,0) declaredDestination:destination];

    sqlite3_finalize(statement);

    return [result retain];
   }

   NSString *sql;

   if(relationshipUsesJoinTable(relationship)){
    NSDictionary *join=[self _joinSpecForRelationship:relationship];
    NSString     *orderBy=[relationship isOrdered]
        ?[NSString stringWithFormat:@" ORDER BY \"%@\"",orderColumnForRelationship(relationship)]
        :@"";

    sql=[NSString stringWithFormat:@"SELECT \"%@\" FROM \"%@\" WHERE \"%@\" = %lld%@",[join objectForKey:@"destinationColumn"],[join objectForKey:@"table"],[join objectForKey:@"ownerColumn"],primaryKey,orderBy];
   }
   else {
    NSRelationshipDescription *inverse=[relationship inverseRelationship];
    NSString                  *orderBy=[relationship isOrdered]
        ?[NSString stringWithFormat:@"\"%@\"",foreignKeyOrderColumn(relationship)]
        :@"Z_PK";

    sql=[NSString stringWithFormat:@"SELECT Z_PK FROM \"%@\" WHERE \"%@\" = %lld%@ ORDER BY %@",tableNameForEntity(destination),columnOfProperty(inverse),primaryKey,[self _onlyRowsOfEntity:destination column:@"Z_ENT"],orderBy];
   }

   sqlite3_stmt *statement=prepareStatement(DATABASE,sql,error);

   if(statement==NULL)
    return nil;

   NSMutableArray *result=[NSMutableArray array];

   while(sqlite3_step(statement)==SQLITE_ROW)
    [result addObject:[self _objectIDForPrimaryKey:sqlite3_column_int64(statement,0) declaredDestination:destination]];

   sqlite3_finalize(statement);

   return [[NSArray alloc] initWithArray:result];
}

/* ------------------------------------------------------------------ */
#pragma mark - Permanent IDs
/* ------------------------------------------------------------------ */

/* Reserves the next primary key for the entity by bumping Z_MAX on the
   root entity's Z_PRIMARYKEY row (subentities share the root's table and
   therefore its key space). */
/* Reserves count keys of entity's root's key space - an entity and its
   subentities draw from one - answering the first of the block, first
   to first+count-1, or 0.  One update and one read, in the transaction
   the caller is in. */
-(long long)_reservePrimaryKeys:(long long)count forEntity:(NSEntityDescription *)entity error:(NSError **)error {
   long long rootID=[self _entityIDForEntity:rootEntity(entity)];

   if(!executeSQL(DATABASE,[NSString stringWithFormat:@"UPDATE Z_PRIMARYKEY SET Z_MAX = Z_MAX + %lld WHERE Z_ENT = %lld",count,rootID],error))
    return 0;

   long long last=pragmaValue(DATABASE,[NSString stringWithFormat:@"SELECT Z_MAX FROM Z_PRIMARYKEY WHERE Z_ENT = %lld",rootID]);

   if(last<count){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"No Z_PRIMARYKEY entry for entity %@",[entity name]] forKey:NSLocalizedDescriptionKey]];
    return 0;
   }
   return last-count+1;
}

-(long long)_nextPrimaryKeyForEntity:(NSEntityDescription *)entity error:(NSError **)error {
   return [self _reservePrimaryKeys:1 forEntity:entity error:error];
}

/* The objects' keys, reserved a block for each root entity rather than
   one committed update for each object: inside a transaction of their
   own, or a savepoint of the caller's - so that on an error none is
   taken, and Z_MAX is as it was. */
-(NSArray *)obtainPermanentIDsForObjects:(NSArray *)array error:(NSError **)error {
   NSMutableDictionary *byRoot=[NSMutableDictionary dictionary];
   NSMutableDictionary *keys=[NSMutableDictionary dictionary];
   BOOL                 ownTransaction=(sqlite3_get_autocommit(DATABASE)!=0);
   BOOL                 ok=YES;

   for(NSManagedObject *object in array){
    NSNumber       *root=[NSNumber numberWithLongLong:[self _entityIDForEntity:rootEntity([object entity])]];
    NSMutableArray *objects=[byRoot objectForKey:root];

    if(objects==nil){
     objects=[NSMutableArray array];
     [byRoot setObject:objects forKey:root];
    }
    [objects addObject:object];
   }

   if(!executeSQL(DATABASE,ownTransaction?@"BEGIN IMMEDIATE":@"SAVEPOINT CDPermanentIDs",error))
    return nil;

   for(NSNumber *root in byRoot){
    NSArray  *objects=[byRoot objectForKey:root];
    long long first=[self _reservePrimaryKeys:(long long)[objects count] forEntity:[[objects objectAtIndex:0] entity] error:error];
    NSUInteger i;

    if(first==0){
     ok=NO;
     break;
    }
    for(i=0;i<[objects count];i++)
     [keys setObject:[NSNumber numberWithLongLong:first+(long long)i] forKey:[NSValue valueWithNonretainedObject:[objects objectAtIndex:i]]];
   }

   if(ok)
    ok=executeSQL(DATABASE,ownTransaction?@"COMMIT":@"RELEASE CDPermanentIDs",error);
   if(!ok){
    if(ownTransaction)
     executeSQL(DATABASE,@"ROLLBACK",NULL);
    else {
     executeSQL(DATABASE,@"ROLLBACK TO CDPermanentIDs",NULL);
     executeSQL(DATABASE,@"RELEASE CDPermanentIDs",NULL);
    }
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
