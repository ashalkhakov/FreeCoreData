/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   GNUstep port adaptations are released under the same MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import <CoreData/NSEntityMigrationPolicy.h>
#import <CoreData/NSEntityMapping.h>
#import <CoreData/NSPropertyMapping.h>
#import <CoreData/NSMigrationManager.h>
#import <CoreData/NSManagedObject.h>
#import <CoreData/NSManagedObjectContext.h>
#import <CoreData/NSEntityDescription.h>
#import <CoreData/NSRelationshipDescription.h>
#import <CoreData/NSCompositeAttributeDescription.h>

NSString * const NSMigrationManagerKey=@"manager";
NSString * const NSMigrationSourceObjectKey=@"source";
NSString * const NSMigrationDestinationObjectKey=@"destination";
NSString * const NSMigrationEntityMappingKey=@"entityMapping";
NSString * const NSMigrationPropertyMappingKey=@"propertyMapping";
NSString * const NSMigrationEntityPolicyKey=@"entityPolicy";

@interface NSMigrationManager(MigrationPrivate)
- (NSManagedObject *)_destinationInstanceForSourceInstance:(NSManagedObject *)sourceInstance;
@end

@implementation NSEntityMigrationPolicy

-(BOOL)beginEntityMapping:(NSEntityMapping *)mapping manager:(NSMigrationManager *)manager error:(NSError **)error {
   return YES;
}

/* The key an expression reads from the source as an inferred mapping of a
   composite's element does - FUNCTION($source, "valueForKey:",
   "location.latitude") - or nil. */
static NSString *sourceKeyPathOfExpression(NSExpression *expression){
   if([expression expressionType]!=NSFunctionExpressionType || ![[expression function] isEqualToString:@"valueForKey:"])
    return nil;

   NSExpression *operand=[expression operand];
   NSArray      *arguments=[expression arguments];

   if([operand expressionType]!=NSVariableExpressionType || ![[operand variable] isEqualToString:NSMigrationSourceObjectKey] ||
      [arguments count]!=1 || [[arguments objectAtIndex:0] expressionType]!=NSConstantValueExpressionType)
    return nil;

   id key=[[arguments objectAtIndex:0] constantValue];

   return ([key isKindOfClass:[NSString class]] && [key rangeOfString:@"."].location!=NSNotFound)?key:nil;
}

/* Puts value at keyPath ("location.meta.label") in the dictionaries of
   composites, by the composite's name, making those on the way. */
static void setCompositeValue(NSMutableDictionary *composites,NSString *keyPath,id value){
   NSArray             *keys=[keyPath componentsSeparatedByString:@"."];
   NSMutableDictionary *level=composites;
   NSUInteger           i;

   for(i=0;i+1<[keys count];i++){
    NSMutableDictionary *next=[level objectForKey:[keys objectAtIndex:i]];

    if(next==nil){
     next=[NSMutableDictionary dictionary];
     [level setObject:next forKey:[keys objectAtIndex:i]];
    }
    level=next;
   }
   [level setObject:value forKey:[keys lastObject]];
}

-(id)_valueForPropertyMapping:(NSPropertyMapping *)propertyMapping sourceInstance:(NSManagedObject *)sInstance entityMapping:(NSEntityMapping *)mapping manager:(NSMigrationManager *)manager {
   NSExpression *expression=[propertyMapping valueExpression];
   NSString     *sourceKeyPath=sourceKeyPathOfExpression(expression);

   /* An element of a composite, read from inside the source's: a managed
      object answers no key path through a composite for its key. */
   if(sourceKeyPath!=nil)
    return [sInstance valueForKeyPath:sourceKeyPath];

   if(expression!=nil){
    NSMutableDictionary *context=[NSMutableDictionary dictionary];

    if(sInstance!=nil)
     [context setObject:sInstance forKey:NSMigrationSourceObjectKey];
    [context setObject:manager forKey:NSMigrationManagerKey];
    [context setObject:mapping forKey:NSMigrationEntityMappingKey];
    [context setObject:propertyMapping forKey:NSMigrationPropertyMappingKey];
    [context setObject:self forKey:NSMigrationEntityPolicyKey];

    return [expression expressionValueWithObject:sInstance context:context];
   }

   /* No expression: copy the identically named source property when it
      exists. */
   NSEntityDescription *sourceEntity=[sInstance entity];

   NSPropertyDescription *sourceProperty=[[sourceEntity propertiesByName] objectForKey:[propertyMapping name]];
   NSPropertyDescription *destinationProperty=[[[manager destinationEntityForEntityMapping:mapping] propertiesByName] objectForKey:[propertyMapping name]];

   if(sourceProperty==nil)
    return nil;
   /* Nor between a composite and what is not one, which moves no value. */
   if([sourceProperty isKindOfClass:[NSCompositeAttributeDescription class]]!=[destinationProperty isKindOfClass:[NSCompositeAttributeDescription class]])
    return nil;

   return [sInstance valueForKey:[propertyMapping name]];
}

-(BOOL)createDestinationInstancesForSourceInstance:(NSManagedObject *)sInstance entityMapping:(NSEntityMapping *)mapping manager:(NSMigrationManager *)manager error:(NSError **)error {
   NSEntityDescription *destinationEntity=[manager destinationEntityForEntityMapping:mapping];

   if(destinationEntity==nil)
    return YES;

   NSManagedObject *dInstance=[NSEntityDescription insertNewObjectForEntityForName:[destinationEntity name] inManagedObjectContext:[manager destinationContext]];

   /* A composite's elements, mapped by their key paths, are put together
      as its dictionary; none with a value leaves it without one. */
   NSMutableDictionary *composites=[NSMutableDictionary dictionary];

   for(NSPropertyMapping *propertyMapping in [mapping attributeMappings]){
    id value=[self _valueForPropertyMapping:propertyMapping sourceInstance:sInstance entityMapping:mapping manager:manager];

    if(value==nil)
     continue;
    if([[propertyMapping name] rangeOfString:@"."].location!=NSNotFound)
     setCompositeValue(composites,[propertyMapping name],value);
    else
     [dInstance setValue:value forKey:[propertyMapping name]];
   }
   for(NSString *name in composites)
    [dInstance setValue:[composites objectForKey:name] forKey:name];

   [manager associateSourceInstance:sInstance withDestinationInstance:dInstance forEntityMapping:mapping];

   return YES;
}

-(BOOL)endInstanceCreationForEntityMapping:(NSEntityMapping *)mapping manager:(NSMigrationManager *)manager error:(NSError **)error {
   return YES;
}

-(BOOL)createRelationshipsForDestinationInstance:(NSManagedObject *)dInstance entityMapping:(NSEntityMapping *)mapping manager:(NSMigrationManager *)manager error:(NSError **)error {
   NSArray         *sourceInstances=[manager sourceInstancesForEntityMappingNamed:[mapping name] destinationInstances:[NSArray arrayWithObject:dInstance]];
   NSManagedObject *sInstance=[sourceInstances lastObject];

   if(sInstance==nil)
    return YES;

   NSDictionary *destinationRelationships=[[dInstance entity] relationshipsByName];

   for(NSPropertyMapping *propertyMapping in [mapping relationshipMappings]){
    NSString                  *name=[propertyMapping name];
    NSRelationshipDescription *relationship=[destinationRelationships objectForKey:name];
    id                         value=[self _valueForPropertyMapping:propertyMapping sourceInstance:sInstance entityMapping:mapping manager:manager];

    if(value==nil)
     continue;

    /* A mapping model written in Xcode fills a relationship with an
       expression that has already done the crossing over - it asks the
       manager for the destination instances of the source objects, as
       FUNCTION($manager, "destinationInstancesForEntityMappingNamed:sourceInstances:",
       "TagToTag", $source.tags) - so what comes back belongs to the
       destination and is used as it is.  Without an expression the value
       is the source's own related objects, and each has to be crossed
       over here. */
    BOOL alreadyDestination=([propertyMapping valueExpression]!=nil);

    if([relationship isToMany]){
     NSMutableSet *destinationSet=[dInstance mutableSetValueForKey:name];

     for(NSManagedObject *related in value){
      NSManagedObject *destinationRelated=alreadyDestination?related:[manager _destinationInstanceForSourceInstance:related];

      if(destinationRelated!=nil)
       [destinationSet addObject:destinationRelated];
     }
    }
    else {
     /* What the manager hands back is a collection, for a to-one too:
        its one object. */
     if(alreadyDestination && [value respondsToSelector:@selector(countByEnumeratingWithState:objects:count:)])
      value=[[value objectEnumerator] nextObject];
     if(value==nil)
      continue;
     NSManagedObject *destinationRelated=alreadyDestination?value:[manager _destinationInstanceForSourceInstance:value];

     if(destinationRelated!=nil)
      [dInstance setValue:destinationRelated forKey:name];
    }
   }

   return YES;
}

-(BOOL)endRelationshipCreationForEntityMapping:(NSEntityMapping *)mapping manager:(NSMigrationManager *)manager error:(NSError **)error {
   return YES;
}

-(BOOL)performCustomValidationForEntityMapping:(NSEntityMapping *)mapping manager:(NSMigrationManager *)manager error:(NSError **)error {
   return YES;
}

-(BOOL)endEntityMapping:(NSEntityMapping *)mapping manager:(NSMigrationManager *)manager error:(NSError **)error {
   return YES;
}

@end
