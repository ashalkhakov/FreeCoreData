/* Copyright (c) 2008 Dan Knapp
   Portions Copyright (c) Christopher J. W. Lloyd / Cocotron Project (https://github.com/cjwl/cocotron)

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import <CoreData/NSPersistentStoreCoordinator.h>
#import "NSXMLPersistentStore.h"
#import "CDRowCache.h"
#import <CoreData/NSManagedObjectModel.h>
#import <CoreData/NSManagedObject.h>
#import <CoreData/NSIncrementalStore.h>
#import <CoreData/CoreDataErrors.h>
#import <CoreData/NSMappingModel.h>
#import <CoreData/NSMigrationManager.h>
#import <CoreData/NSEntityDescription.h>
#import <CoreData/NSManagedObjectContext.h>
#import <CoreData/NSFetchRequest.h>
#import <CoreData/NSAttributeDescription.h>
#import <CoreData/NSRelationshipDescription.h>
#import "NSInMemoryPersistentStore.h"
#import "NSSQLitePersistentStore.h"
#import <CoreData/CDExternalDataStore.h>
#import "NSManagedObjectID-Private.h"
#import "NSManagedObject-Private.h"
#import "NSDerivedAttributeDescription-Private.h"
#import "NSPersistentHistory-Private.h"
#import "CoreDataUtilities.h"
#import <CoreData/NSPersistentStoreDescription.h>
#include <dispatch/dispatch.h>

/* What the SQL backends' store classes answer (CDSQLStore.h). */
@protocol CDDestroyableStore
+ (BOOL)destroyStoreAtURL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error;
@end

NSString * const NSStoreTypeKey=@"NSStoreType";
NSString * const NSStoreUUIDKey=@"NSStoreUUID";
NSString * const NSStoreModelVersionHashesKey=@"NSStoreModelVersionHashes";
NSString * const NSStoreModelVersionIdentifiersKey=@"NSStoreModelVersionIdentifiers";

NSString * const NSXMLStoreType=@"XML";
NSString * const NSSQLiteStoreType=@"SQLite";
NSString * const NSSQLiteManualVacuumOption=@"NSSQLiteManualVacuumOption";
NSString * const CDRowCacheRetainedRowsOption=@"CDRowCacheRetainedRowsOption";
NSString * const CDRowCacheRetentionIntervalOption=@"CDRowCacheRetentionIntervalOption";
NSString * const NSInMemoryStoreType=@"InMemory";
NSString * const NSMigratePersistentStoresAutomaticallyOption=@"NSMigratePersistentStoresAutomaticallyOption";
NSString * const NSReadOnlyPersistentStoreOption=@"NSReadOnlyPersistentStoreOption";
NSString * const NSInferMappingModelAutomaticallyOption=@"NSInferMappingModelAutomaticallyOption";
NSString * const NSIgnorePersistentStoreVersioningOption=@"NSIgnorePersistentStoreVersioningOption";

NSString * const NSPersistentStoreCoordinatorStoresDidChangeNotification=@"NSPersistentStoreCoordinatorStoresDidChangeNotification";
NSString * const NSAddedPersistentStoresKey=@"added";
NSString * const NSRemovedPersistentStoresKey=@"removed";
NSString * const NSUUIDChangedPersistentStoresKey=@"changedUUID";

NSString * const NSPersistentHistoryTrackingKey=@"NSPersistentHistoryTrackingKey";
NSString * const NSPersistentStoreRemoteChangeNotificationPostOptionKey=@"NSPersistentStoreRemoteChangeNotificationOptionKey";
NSString * const NSPersistentStoreRemoteChangeNotification=@"NSPersistentStoreRemoteChangeNotification";
NSString * const NSPersistentHistoryTokenKey=@"historyToken";

/* Implemented by stores that track persistent history (the SQLite
   store); other store classes are simply skipped when a token is
   assembled. */
@interface NSPersistentStore(CDModelCache)
/* Implemented by store classes that keep the model in the store (the
   SQLite one does); asked only when the bundles hold no matching model. */
+(NSManagedObjectModel *)_cachedModelForPersistentStoreWithURL:(NSURL *)url options:(NSDictionary *)options;
@end

@interface NSPersistentStore(CDHistoryTracking)
-(BOOL)_historyTrackingEnabled;
-(long long)_lastHistoryTransactionNumber;
@end

@implementation NSPersistentStoreCoordinator

static NSMutableDictionary *_storeTypes=nil;

+(void)initialize {
   if(self==[NSPersistentStoreCoordinator class]){
    _storeTypes=[NSMutableDictionary new];
    [_storeTypes setObject:[NSInMemoryPersistentStore class] forKey:NSInMemoryStoreType];
    [_storeTypes setObject:[NSXMLPersistentStore class] forKey:NSXMLStoreType];
    [_storeTypes setObject:[NSSQLitePersistentStore class] forKey:NSSQLiteStoreType];
   }
}

+(NSDictionary *)registeredStoreTypes {
    return _storeTypes;
}

+(void)registerStoreClass:(Class)storeClass forStoreType:(NSString *)storeType {
   [_storeTypes setObject:storeClass forKey:storeType];
}

-initWithManagedObjectModel:(NSManagedObjectModel *)model {
   _lock=[[NSRecursiveLock alloc] init];
   _model=[model retain];
   _stores=[[NSMutableArray alloc] init];
   _rowCache=[[CDRowCache alloc] init];

   /* The model is in use from here on: freeze its entities and make
      sure every entity's generated property accessors exist - however
      the model was built (compiled and decoded, or assembled in
      code). */
   for(NSEntityDescription *entity in [model entities])
    [entity _setInstantiated];

   return self;
}

-(void)dealloc {
   [_lock release];
   [_model release];
   [_stores release];
   [_rowCache release];
   [super dealloc];
}

-(NSManagedObjectModel *)managedObjectModel {
   return _model;
}

/* Version hashes for the entities in the given configuration (all
   entities when configuration is nil). */
-(NSDictionary *)_versionHashesForConfiguration:(NSString *)configuration {
   if(configuration==nil)
    return [_model entityVersionHashesByName];

   NSMutableDictionary *result=[NSMutableDictionary dictionary];

   for(NSEntityDescription *entity in [_model entitiesForConfiguration:configuration])
    [result setObject:[entity versionHash] forKey:[entity name]];

   return result;
}

/* Checks whether the on-disk store at storeURL is compatible with the
   coordinator's model, and performs an in-place automatic migration when
   requested. Returns NO with an error when the store is incompatible. */
-(BOOL)_checkVersionCompatibilityOfStoreClass:(Class)class type:(NSString *)storeType configuration:(NSString *)configuration URL:(NSURL *)storeURL options:(NSDictionary *)options error:(NSError **)error {
   if(storeURL==nil)
    return YES;

   if([[options objectForKey:NSIgnorePersistentStoreVersioningOption] boolValue])
    return YES;

   NSDictionary *metadata=[class metadataForPersistentStoreWithURL:storeURL error:NULL];

   /* New stores and stores without version information are accepted. */
   if([metadata objectForKey:NSStoreModelVersionHashesKey]==nil)
    return YES;

   if([_model isConfiguration:configuration compatibleWithStoreMetadata:metadata])
    return YES;

   if(![[options objectForKey:NSMigratePersistentStoresAutomaticallyOption] boolValue]){
    if(error!=NULL){
     NSDictionary *userInfo=[NSDictionary dictionaryWithObject:@"The model used to open the store is incompatible with the one used to create the store" forKey:NSLocalizedDescriptionKey];

     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreIncompatibleVersionHashError userInfo:userInfo];
    }
    return NO;
   }

   NSManagedObjectModel *sourceModel=[NSManagedObjectModel mergedModelFromBundles:nil forStoreMetadata:metadata];

   /* Failing that, the model the store itself was written with, which is
      where Apple looks too (its Z_MODELCACHE): a model built in code, or
      one whose compiled copy is no longer in any bundle, is otherwise a
      store nothing can migrate. */
   if(sourceModel==nil && [class respondsToSelector:@selector(_cachedModelForPersistentStoreWithURL:options:)])
    sourceModel=[class _cachedModelForPersistentStoreWithURL:storeURL options:options];

   if(sourceModel==nil){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSMigrationMissingSourceModelError userInfo:[NSDictionary dictionaryWithObject:@"Can't find source model for migration" forKey:NSLocalizedDescriptionKey]];
    return NO;
   }

   NSMappingModel *mappingModel=[NSMappingModel mappingModelFromBundles:nil forSourceModel:sourceModel destinationModel:_model];

   NSError *inferenceError=nil;

   if(mappingModel==nil && [[options objectForKey:NSInferMappingModelAutomaticallyOption] boolValue])
    mappingModel=[NSMappingModel inferredMappingModelForSourceModel:sourceModel destinationModel:_model error:&inferenceError];

   /* Why none could be inferred, if one was tried, goes with it - as
      Apple's NSUnderlyingError. */
   if(mappingModel==nil){
    if(error!=NULL){
     NSMutableDictionary *userInfo=[NSMutableDictionary dictionaryWithObject:@"Can't find mapping model for migration" forKey:NSLocalizedDescriptionKey];

     if(inferenceError!=nil)
      [userInfo setObject:inferenceError forKey:NSUnderlyingErrorKey];
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSMigrationMissingMappingModelError userInfo:userInfo];
    }
    return NO;
   }

   /* Named so that its extension stays the store's own: the directory a
      SQLite store keeps beside its file is named after the name before
      it, and the migrated store's must not be the original's. */
   NSString           *extension=[[storeURL path] pathExtension];
   NSString           *temporaryPath=[[[storeURL path] stringByDeletingPathExtension] stringByAppendingString:@"~migrated"];
   NSURL              *temporaryURL=[NSURL fileURLWithPath:([extension length]>0)?[temporaryPath stringByAppendingPathExtension:extension]:temporaryPath];
   NSMigrationManager *manager=[[[NSMigrationManager alloc] initWithSourceModel:sourceModel destinationModel:_model] autorelease];

   /* The store's own options go to both ends of the migration.  Chiefly
      NSPersistentHistoryTrackingKey: a store that tracks history has to
      migrate into one that does, or the destination keeps the source's
      UUID - the same store, as far as any token says - while starting its
      transaction numbering again, and a token held from before the
      migration then names a transaction that will not come round again
      for as many saves as the store had made.  The migration's own keys
      do not travel, and neither does read-only: the destination is
      written to by definition. */
   NSMutableDictionary *migrationOptions=[NSMutableDictionary dictionaryWithDictionary:(options!=nil)?options:[NSDictionary dictionary]];

   [migrationOptions removeObjectForKey:NSMigratePersistentStoresAutomaticallyOption];
   [migrationOptions removeObjectForKey:NSInferMappingModelAutomaticallyOption];
   [migrationOptions removeObjectForKey:NSReadOnlyPersistentStoreOption];

   if(![manager migrateStoreFromURL:storeURL type:storeType options:migrationOptions withMappingModel:mappingModel toDestinationURL:temporaryURL destinationType:storeType destinationOptions:migrationOptions error:error])
    return NO;

   /* Release the manager's stores (closing their connections, e.g. SQLite
      file descriptors) before deleting and renaming the files underneath
      them. */
   [manager reset];

   NSFileManager *fileManager=[NSFileManager defaultManager];

   if(![fileManager removeItemAtPath:[storeURL path] error:error])
    return NO;

   if(![fileManager moveItemAtPath:[temporaryURL path] toPath:[storeURL path] error:error])
    return NO;

   /* What the store keeps beside its file (external binary data) goes
      with it: the migrated store's in place of the original's. */
   NSString *support=CDSQLiteSupportDirectoryForStoreURL(storeURL);
   NSString *migratedSupport=CDSQLiteSupportDirectoryForStoreURL(temporaryURL);

   [fileManager removeItemAtPath:support error:NULL];
   if([fileManager fileExistsAtPath:migratedSupport] && ![fileManager moveItemAtPath:migratedSupport toPath:support error:error])
    return NO;
   return YES;
}

/* Stamps the store's metadata with the version hashes and identifiers of
   the coordinator's model so that compatibility can be verified when the
   store is reopened later. */
-(void)_stampVersioningMetadataForStore:(NSAtomicStore *)store configuration:(NSString *)configuration {
   NSMutableDictionary *metadata=[NSMutableDictionary dictionaryWithDictionary:[store metadata]];

   [metadata setObject:[self _versionHashesForConfiguration:configuration] forKey:NSStoreModelVersionHashesKey];
   [metadata setObject:[[_model versionIdentifiers] allObjects] forKey:NSStoreModelVersionIdentifiersKey];

   [store setMetadata:metadata];
}

/* The store a description describes, added now, and the error if it
   failed.  Unlike addPersistentStoreWithType:..., and as Apple's does, it
   makes the store file's directory when there is none. */
-(NSError *)_addStoreForDescription:(NSPersistentStoreDescription *)description {
   NSMutableDictionary *options=[NSMutableDictionary dictionaryWithDictionary:[description options]];
   NSURL               *storeURL=[description URL];
   NSError             *error=nil;

   if([description shouldMigrateStoreAutomatically])
    [options setObject:[NSNumber numberWithBool:YES] forKey:NSMigratePersistentStoresAutomaticallyOption];
   if([description shouldInferMappingModelAutomatically])
    [options setObject:[NSNumber numberWithBool:YES] forKey:NSInferMappingModelAutomaticallyOption];

   if([storeURL isFileURL])
    [[NSFileManager defaultManager]
        createDirectoryAtPath:[[storeURL path] stringByDeletingLastPathComponent]
  withIntermediateDirectories:YES
                   attributes:nil
                        error:NULL];

   if([self addPersistentStoreWithType:[description type]
                         configuration:[description configuration]
                                   URL:storeURL
                               options:options
                                 error:&error]!=nil)
    return nil;

   return error;
}

-(void)addPersistentStoreWithDescription:(NSPersistentStoreDescription *)description completionHandler:(void (^)(NSPersistentStoreDescription *,NSError *))handler {
   if(![description shouldAddStoreAsynchronously]){
    handler(description,[self _addStoreForDescription:description]);
    return;
   }

   BOOL calledOnMainThread=[NSThread isMainThread];

   handler=[handler copy];
   [self retain];
   [description retain];
   dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT,0),^{
     NSAutoreleasePool *pool=[[NSAutoreleasePool alloc] init];
     NSError           *error=[[self _addStoreForDescription:description] retain];

     if(calledOnMainThread)
      dispatch_async(dispatch_get_main_queue(),^{
        handler(description,error);
        [error release];
        [description release];
        [handler release];
        [self release];
       });
     else {
      handler(description,error);
      [error release];
      [description release];
      [handler release];
      [self release];
     }
     [pool release];
    });
}

-(NSPersistentStore *)addPersistentStoreWithType:(NSString *)storeType configuration:(NSString *)configuration URL:(NSURL *)storeURL options:(NSDictionary *)options error:(NSError **)error {
   /* Unsupported or malformed derivation expressions are rejected when
      the first store is added, for every store type. */
   if(!_NSValidateDerivedAttributesInModel([self managedObjectModel],error))
    return nil;

   if(storeType==nil){
    for(Class class in [_storeTypes allValues]){
     NSDictionary *metadata=[class metadataForPersistentStoreWithURL:storeURL error:nil];
     if((storeType=[metadata objectForKey:NSStoreTypeKey])!=nil)
      break;
    }
   }
   
   Class          class=[[[self class] registeredStoreTypes] objectForKey:storeType];

   if([class isSubclassOfClass:[NSIncrementalStore class]]){
    /* Verify (and, when requested, migrate) the on-disk store before it
       is opened, like the atomic-store path below.  Only stores which can
       read metadata from disk (e.g. the SQLite store) participate;
       incremental store classes which inherit the abstract
       +metadataForPersistentStoreWithURL:error: are skipped. */
    if([class methodForSelector:@selector(metadataForPersistentStoreWithURL:error:)]!=[NSPersistentStore methodForSelector:@selector(metadataForPersistentStoreWithURL:error:)]){
     if(![self _checkVersionCompatibilityOfStoreClass:class type:storeType configuration:configuration URL:storeURL options:options error:error])
      return nil;
    }

    NSIncrementalStore *store=[[[class alloc] initWithPersistentStoreCoordinator:self configurationName:configuration URL:storeURL options:options] autorelease];

    if(![store loadMetadata:error])
     return nil;

    /* Apple verifies that the store's type matches the requested store
       type after -loadMetadata: returns and fails with
       NSPersistentStoreTypeMismatchError (134010) if it does not. */
    if(storeType!=nil && ![storeType isEqualToString:[store type]]){
     if(error!=NULL){
      NSDictionary *userInfo=[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"The store type '%@' does not match the requested type '%@'",[store type],storeType] forKey:NSLocalizedDescriptionKey];

      *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreTypeMismatchError userInfo:userInfo];
     }
     return nil;
    }

    NSString *uuid=[[store metadata] objectForKey:NSStoreUUIDKey];

    if(uuid!=nil)
     [store setIdentifier:uuid];

    NSInteger retainedRows=[[options objectForKey:CDRowCacheRetainedRowsOption] integerValue];

    if(retainedRows>0)
     [_rowCache retainRowsOfStore:store limit:retainedRows interval:[[options objectForKey:CDRowCacheRetentionIntervalOption] doubleValue]];

    [_stores addObject:store];
    [store didAddToPersistentStoreCoordinator:self];

    return store;
   }

   /* Verify (and, when requested, migrate) the on-disk store before it is
      opened so the current model reads up-to-date data. */
   if(![self _checkVersionCompatibilityOfStoreClass:class type:storeType configuration:configuration URL:storeURL options:options error:error])
    return nil;

   NSAtomicStore *store=[[[class alloc] initWithPersistentStoreCoordinator:self configurationName:configuration URL:storeURL options:options] autorelease];

   if(![store load:error])
    return nil;

   [self _stampVersioningMetadataForStore:store configuration:configuration];

   [_stores addObject:store];

   return store;
}

-(BOOL)setURL:(NSURL *)url forPersistentStore:(NSPersistentStore *)store {
   [store setURL:url];
   return YES;
}

- (BOOL)removePersistentStore:(NSPersistentStore *)store error:(NSError **)error {
   NSArray      *remove=[NSArray arrayWithObject:store];
   NSDictionary *userInfo=[NSDictionary dictionaryWithObject:remove forKey:NSRemovedPersistentStoresKey];

   [store willRemoveFromPersistentStoreCoordinator:self];

   [[NSNotificationCenter defaultCenter] postNotificationName:NSPersistentStoreCoordinatorStoresDidChangeNotification object:self userInfo:userInfo];
   
   [_stores removeObjectIdenticalTo:store];
   [_rowCache forgetRowsOfStore:store];
   
   return YES;
}

-(CDRowCache *)_rowCache {
   return _rowCache;
}

/* How many objects a migration holds at once: it works through a store a
   batch at a time, saving and letting go of each, so that what it keeps
   for the whole store is two object IDs per object. */
enum { CDMigrationBatchSize=1000 };

/* The objects to copy, a batch at a time: each entity's own (not its
   subentities', which are fetched as themselves), as IDs, in batches of
   one entity each. */
-(NSArray *)_batchesOfStore:(NSPersistentStore *)store inContext:(NSManagedObjectContext *)context error:(NSError **)error {
   NSString       *configuration=[store configurationName];
   /* No configuration: the default one, which has every entity. */
   NSArray        *entities=(configuration!=nil)?[[self managedObjectModel] entitiesForConfiguration:configuration]:[[self managedObjectModel] entities];
   NSMutableArray *batches=[NSMutableArray array];

   for(NSEntityDescription *entity in entities){
    if([entity isAbstract])
     continue;

    NSFetchRequest *fetch=[[[NSFetchRequest alloc] init] autorelease];

    [fetch setEntity:entity];
    [fetch setIncludesSubentities:NO];
    [fetch setResultType:NSManagedObjectIDResultType];
    [fetch setAffectedStores:[NSArray arrayWithObject:store]];

    NSArray *found=[context executeFetchRequest:fetch error:error];

    if(found==nil)
     return nil;

    NSUInteger start;

    for(start=0;start<[found count];start+=CDMigrationBatchSize)
     [batches addObject:[found subarrayWithRange:NSMakeRange(start,MIN((NSUInteger)CDMigrationBatchSize,[found count]-start))]];
   }
   return batches;
}

/* One batch's objects, in one fetch, in the batch's order - with their
   relationships too, when those are what is wanted. */
-(NSArray *)_objectsOfBatch:(NSArray *)batch inStore:(NSPersistentStore *)store context:(NSManagedObjectContext *)context withRelationships:(BOOL)withRelationships error:(NSError **)error {
   NSEntityDescription *entity=[[batch objectAtIndex:0] entity];
   NSFetchRequest      *fetch=[[[NSFetchRequest alloc] init] autorelease];

   [fetch setEntity:entity];
   [fetch setIncludesSubentities:NO];
   [fetch setAffectedStores:[NSArray arrayWithObject:store]];
   [fetch setPredicate:[NSPredicate predicateWithFormat:@"self IN %@",batch]];
   [fetch setReturnsObjectsAsFaults:NO];
   if(withRelationships)
    [fetch setRelationshipKeyPathsForPrefetching:[[entity relationshipsByName] allKeys]];

   NSArray *found=[context executeFetchRequest:fetch error:error];

   if(found==nil)
    return nil;

   NSMutableDictionary *byID=[NSMutableDictionary dictionaryWithCapacity:[found count]];
   NSMutableArray      *ordered=[NSMutableArray arrayWithCapacity:[batch count]];

   for(NSManagedObject *object in found)
    [byID setObject:object forKey:[object objectID]];
   /* Any the fetch did not find - a store that cannot match IDs in a
      predicate - is read by its ID, rather than left out. */
   for(NSManagedObjectID *objectID in batch){
    NSManagedObject *object=[byID objectForKey:objectID];

    if(object==nil)
     object=[context existingObjectWithID:objectID error:error];
    if(object==nil)
     return nil;
    [ordered addObject:object];
   }
   return ordered;
}

/* Saves the batch and lets go of it - unless the copy is to be saved at
   once, at the end - or fails with error set.  The error outlives the
   batch's autorelease pool. */
static BOOL finishBatch(NSManagedObjectContext *context,NSAutoreleasePool *pool,BOOL atOnce,BOOL ok,NSError **error){
   if(ok && !atOnce)
    ok=[context save:error];
   if(ok && !atOnce)
    [context reset];
   if(!ok && error!=NULL)
    [*error retain];
   [pool release];
   if(!ok && error!=NULL)
    [*error autorelease];
   return ok;
}

/* Every object of store copied into target, which has the same
   configuration, a batch at a time: their attributes first, recording the
   copy of each; then their relationships, pointed at the copies - ordered
   to-manys after every other, since setting a relationship sets its
   inverse, and an inverse that is an ordered to-many takes each new member
   at its end, so only a value set after every other keeps its order.

   Each batch is saved and let go of, so a store of any size is copied in
   the memory a batch takes - unless atOnce, when the copy is saved in one,
   at the end, and a failure leaves the target as it was. */
-(BOOL)_copyObjectsOfStore:(NSPersistentStore *)store toStore:(NSPersistentStore *)target inContext:(NSManagedObjectContext *)context atOnce:(BOOL)atOnce error:(NSError **)error {
   NSArray             *batches=[self _batchesOfStore:store inContext:context error:error];
   NSMutableDictionary *copies=[NSMutableDictionary dictionary];   /* original's ID -> copy's */

   if(batches==nil)
    return NO;

   for(NSArray *batch in batches){
    NSAutoreleasePool *pool=[NSAutoreleasePool new];
    NSArray           *originals=[self _objectsOfBatch:batch inStore:store context:context withRelationships:NO error:error];
    NSMutableArray    *made=[NSMutableArray array];

    for(NSManagedObject *original in originals){
     NSEntityDescription *entity=[original entity];
     NSManagedObject     *copy=[NSEntityDescription insertNewObjectForEntityForName:[entity name] inManagedObjectContext:context];

     [context assignObject:copy toPersistentStore:target];
     for(NSAttributeDescription *attribute in [[entity attributesByName] allValues]){
      if([attribute isTransient] || [attribute isKindOfClass:[NSDerivedAttributeDescription class]])
       continue;
      [copy _setModeledValue:[original valueForKey:[attribute name]] forKey:[attribute name]];
     }
     [made addObject:copy];
    }

    /* The copies' IDs are the ones they keep once they are saved, so
       they are taken permanent ones now. */
    BOOL ok=(originals!=nil) && [context obtainPermanentIDsForObjects:made error:error];

    if(ok){
     NSUInteger i;

     for(i=0;i<[made count];i++)
      [copies setObject:[[made objectAtIndex:i] objectID] forKey:[[originals objectAtIndex:i] objectID]];
    }
    if(!finishBatch(context,pool,atOnce,ok,error))
     return NO;
   }

   int orderedPass;

   for(orderedPass=0;orderedPass<2;orderedPass++)
    for(NSArray *batch in batches){
     NSAutoreleasePool *pool=[NSAutoreleasePool new];
     NSArray           *originals=[self _objectsOfBatch:batch inStore:store context:context withRelationships:YES error:error];

     for(NSManagedObject *original in originals){
      NSManagedObject *copy=[context objectWithID:[copies objectForKey:[original objectID]]];

      for(NSRelationshipDescription *relationship in [[[original entity] relationshipsByName] allValues]){
       if([relationship isTransient] || [relationship isOrdered]!=(orderedPass==1))
        continue;

       NSString *name=[relationship name];
       id        value=[original valueForKey:name];

       if(![relationship isToMany]){
        NSManagedObjectID *mapped=(value!=nil)?[copies objectForKey:[value objectID]]:nil;

        [copy _setModeledValue:(mapped!=nil)?[context objectWithID:mapped]:nil forKey:name];
        continue;
       }

       NSMutableArray *related=[NSMutableArray array];

       for(NSManagedObject *each in value){
        NSManagedObjectID *mapped=[copies objectForKey:[each objectID]];

        if(mapped!=nil)
         [related addObject:[context objectWithID:mapped]];
       }
       if([relationship isOrdered])
        [copy _setModeledValue:[NSOrderedSet orderedSetWithArray:related] forKey:name];
       else
        [copy _setModeledValue:[NSSet setWithArray:related] forKey:name];
      }
     }
     if(!finishBatch(context,pool,atOnce,originals!=nil,error))
      return NO;
    }
   return atOnce?[context save:error]:YES;
}

/* A store made for a migration that did not finish is taken away again: a
   SQLite file and the files beside it, or what a store class that knows how
   to destroy its stores (the SQL backends) destroys. */
-(void)_destroyStoreAtURL:(NSURL *)URL type:(NSString *)storeType options:(NSDictionary *)options {
   Class storeClass=[[[self class] registeredStoreTypes] objectForKey:storeType];

   if([storeClass respondsToSelector:@selector(destroyStoreAtURL:options:error:)]){
    [(Class<CDDestroyableStore>)storeClass destroyStoreAtURL:URL options:options error:NULL];
    return;
   }
   if([URL isFileURL]){
    NSFileManager *files=[NSFileManager defaultManager];

    for(NSString *suffix in [NSArray arrayWithObjects:@"",@"-wal",@"-shm",@"-journal",nil])
     [files removeItemAtPath:[[URL path] stringByAppendingString:suffix] error:NULL];
    [files removeItemAtPath:CDSQLiteSupportDirectoryForStoreURL(URL) error:NULL];
   }
}

-(BOOL)destroyPersistentStoreAtURL:(NSURL *)URL withType:(NSString *)storeType options:(NSDictionary *)options error:(NSError **)error {
   Class storeClass=[[[self class] registeredStoreTypes] objectForKey:storeType];

   /* External values kept where the options say: taken away too, where
      they can be. */
   id external=[options objectForKey:CDExternalDataStoreOption];

   if([external respondsToSelector:@selector(removeAllDataWithError:)] &&
      ![(id<CDExternalDataStore>)external removeAllDataWithError:error])
    return NO;

   if([storeType isEqualToString:NSSQLiteStoreType])
    return [NSSQLitePersistentStore _destroyStoreAtURL:URL error:error];
   if([storeClass respondsToSelector:@selector(destroyStoreAtURL:options:error:)])
    return [(Class<CDDestroyableStore>)storeClass destroyStoreAtURL:URL options:options error:error];
   if([URL isFileURL] && [[NSFileManager defaultManager] fileExistsAtPath:[URL path]])
    return [[NSFileManager defaultManager] removeItemAtPath:[URL path] error:error];
   return YES;
}

-(BOOL)replacePersistentStoreAtURL:(NSURL *)destinationURL destinationOptions:(NSDictionary *)destinationOptions withPersistentStoreFromURL:(NSURL *)sourceURL sourceOptions:(NSDictionary *)sourceOptions storeType:(NSString *)storeType error:(NSError **)error {
   NSFileManager *files=[NSFileManager defaultManager];

   /* External values kept elsewhere than beside the files: a copy of the
      files would name the source's, so the objects are copied instead. */
   BOOL externalElsewhere=([sourceOptions objectForKey:CDExternalDataStoreOption]!=nil ||
                           [destinationOptions objectForKey:CDExternalDataStoreOption]!=nil);

   if([storeType isEqualToString:NSSQLiteStoreType] && !externalElsewhere)
    return [NSSQLitePersistentStore _replaceStoreAtURL:destinationURL withStoreAtURL:sourceURL error:error];

   /* A store kept in a file: the file copied. */
   if([sourceURL isFileURL] && [destinationURL isFileURL] && ![storeType isEqualToString:NSSQLiteStoreType]){
    if(![files fileExistsAtPath:[sourceURL path]]){
     if(error!=NULL)
      *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadNoSuchFileError userInfo:[NSDictionary dictionaryWithObject:[sourceURL path] forKey:NSFilePathErrorKey]];
     return NO;
    }
    [files removeItemAtPath:[destinationURL path] error:NULL];
    return [files copyItemAtPath:[sourceURL path] toPath:[destinationURL path] error:error];
   }

   /* Any other (a database on a server, or values kept elsewhere): the
      destination emptied, then given every object of the source, through
      a coordinator of its own.  When both keep their values in one
      external data store, what is kept there stays: the source's are
      among it. */
   NSDictionary *emptying=destinationOptions;
   id            external=[destinationOptions objectForKey:CDExternalDataStoreOption];

   if(external!=nil && external==[sourceOptions objectForKey:CDExternalDataStoreOption]){
    NSMutableDictionary *withoutExternal=[NSMutableDictionary dictionaryWithDictionary:destinationOptions];

    [withoutExternal removeObjectForKey:CDExternalDataStoreOption];
    emptying=withoutExternal;
   }
   if(![self destroyPersistentStoreAtURL:destinationURL withType:storeType options:emptying error:error])
    return NO;

   NSPersistentStoreCoordinator *copier=[[[self class] alloc] initWithManagedObjectModel:_model];
   NSPersistentStore            *source=[copier addPersistentStoreWithType:storeType configuration:nil URL:sourceURL options:sourceOptions error:error];
   BOOL                          copied=(source!=nil &&
                                         [copier migratePersistentStore:source toURL:destinationURL options:destinationOptions withType:storeType error:error]!=nil);

   [copier release];
   return copied;
}

/* As Apple's: a store of storeType at URL, with store's configuration,
   given every object store has and its metadata (but its type and UUID,
   the new store's own); then store is removed from the coordinator (its
   file, or database, is left as it was).  The new store is returned; nil,
   with store left in place, when it cannot be made or filled.

   A new store is filled a batch at a time, so that a large store moves in
   little memory, and one that cannot be filled is destroyed again - where
   Apple's, which saves the copy in one, leaves its empty file.  Into a
   store that was there already (a migration adds to it, as Apple's does)
   the copy is saved in one, so that a failure leaves it as it was.

   Apple's also takes another coordinator's store; this one does not (it
   fetches through itself). */
-(NSPersistentStore *)migratePersistentStore:(NSPersistentStore *)store toURL:(NSURL *)URL options:(NSDictionary *)options withType:(NSString *)storeType error:(NSError **)error {
   if(![_stores containsObject:store]){
    if(error!=NULL){
     NSDictionary *userInfo=[NSDictionary dictionaryWithObject:@"The store to migrate is not one of this coordinator's" forKey:NSLocalizedDescriptionKey];

     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreOperationError userInfo:userInfo];
    }
    return nil;
   }

   BOOL existed=(URL!=nil && [[self class] metadataForPersistentStoreOfType:storeType URL:URL options:options error:NULL]!=nil);
   NSPersistentStore *target=[self addPersistentStoreWithType:storeType configuration:[store configurationName] URL:URL options:options error:error];

   if(target==nil)
    return nil;

   NSAutoreleasePool      *pool=[NSAutoreleasePool new];
   NSManagedObjectContext *context=[[NSManagedObjectContext alloc] init];
   NSError                *failure=nil;
   BOOL                    copied;
   NSMutableDictionary    *metadata=[[[self metadataForPersistentStore:target] mutableCopy] autorelease];
   NSDictionary           *old=[self metadataForPersistentStore:store];

   for(NSString *key in old){
    if([key isEqualToString:NSStoreTypeKey] || [key isEqualToString:NSStoreUUIDKey])
     continue;
    [metadata setObject:[old objectForKey:key] forKey:key];
   }
   [self setMetadata:metadata forPersistentStore:target];

   [context setPersistentStoreCoordinator:self];
   [context setUndoManager:nil];
   copied=[self _copyObjectsOfStore:store toStore:target inContext:context atOnce:existed error:&failure];
   [failure retain];
   [context release];
   [pool release];
   [failure autorelease];

   if(!copied){
    [self removePersistentStore:target error:NULL];
    if(!existed)
     [self _destroyStoreAtURL:URL type:storeType options:options];
    if(error!=NULL)
     *error=failure;
    return nil;
   }

   [target retain];
   [self removePersistentStore:store error:NULL];
   return [target autorelease];
}

/* A copy, as Apple's: a caller removing stores while it goes through
   them goes through the stores there were. */
-(NSArray *)persistentStores {
   return [[_stores copy] autorelease];
}

-(NSPersistentStore *)persistentStoreForURL:(NSURL *)URL {
   for(NSPersistentStore *check in _stores){
    if([[check URL] isEqual:URL])
     return check;
   }
   
   return nil;
}

-(NSURL *)URLForPersistentStore:(NSPersistentStore *)store {
   return [store URL];
}

-(void)lock {
   [_lock lock];
}


-(BOOL)tryLock {
   return [_lock tryLock];
}

-(void)unlock {
   [_lock unlock];
}

-(NSPersistentHistoryToken *)currentPersistentHistoryTokenFromStores:(NSArray *)stores {
   NSMutableDictionary *positions=[NSMutableDictionary dictionary];

   [self lock];
   if(stores==nil)
    stores=[[_stores copy] autorelease];

   for(NSPersistentStore *store in stores){
    if(![store respondsToSelector:@selector(_historyTrackingEnabled)] || ![store _historyTrackingEnabled])
     continue;

    [positions setObject:[NSNumber numberWithLongLong:[store _lastHistoryTransactionNumber]] forKey:[store identifier]];
   }
   [self unlock];

   if([positions count]==0)
    return nil;

   return [[[NSPersistentHistoryToken alloc] _initWithPositions:positions] autorelease];
}

-(NSDictionary *)metadataForPersistentStore:(NSPersistentStore *)store {
   return [store metadata];
}

- (void)setMetadata:(NSDictionary *)value forPersistentStore:(NSPersistentStore *)store {
   [store setMetadata:value];
}

/* An unregistered store type: nothing can be said about the URL, and a
   caller reading *error after a nil return has to find something there. */
+(Class)_storeClassForType:(NSString *)storeType error:(NSError **)error {
   Class check=[[self registeredStoreTypes] objectForKey:storeType];

   if(check==nil && error!=NULL){
    NSDictionary *userInfo=[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"No persistent store class is registered for the type '%@'",storeType] forKey:NSLocalizedDescriptionKey];

    *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreInvalidTypeError userInfo:userInfo];
   }
   return check;
}

/* The four of these go through the store class's options-aware pair, whose
   default drops the options again: a store that cares (a SQL backend whose
   schema is in its options) overrides that pair, and then asking for a
   store's metadata with the options it is opened with reaches the store
   that was asked about rather than whatever the connection's default
   schema holds. */
+(BOOL)setMetadata:(NSDictionary *)metadata forPersistentStoreOfType:(NSString *)storeType URL:(NSURL *)url error:(NSError **)error {
   return [self setMetadata:metadata forPersistentStoreOfType:storeType URL:url options:nil error:error];
}

+(NSDictionary *)metadataForPersistentStoreOfType:(NSString *)storeType URL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error {
   Class check=[self _storeClassForType:storeType error:error];

   if(check==Nil)
    return nil;

   return [check metadataForPersistentStoreWithURL:url options:options error:error];
}

+(BOOL)setMetadata:(NSDictionary *)metadata forPersistentStoreOfType:(NSString *)storeType URL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error {
   Class check=[self _storeClassForType:storeType error:error];

   if(check==Nil)
    return NO;

   return [check setMetadata:metadata forPersistentStoreWithURL:url options:options error:error];
}

+(NSDictionary *)metadataForPersistentStoreOfType:(NSString *)storeType URL:(NSURL *)url error:(NSError **)error {
   return [self metadataForPersistentStoreOfType:storeType URL:url options:nil error:error];
}

-(NSPersistentStore *)_persistentStoreWithIdentifier:(NSString *)identifier {
   for(NSPersistentStore *check in _stores)
    if([[check identifier] isEqualToString:identifier])
     return check;
   
   return nil;
}

-(NSPersistentStore *)_persistentStoreForObjectID:(NSManagedObjectID *)objectID {
   NSEntityDescription  *entity=[objectID entity];
   NSString             *storeIdentifier=[objectID storeIdentifier];
   NSPersistentStore    *check=[self _persistentStoreWithIdentifier:storeIdentifier];
   
   if(check!=nil)
    return check;
    
   NSManagedObjectModel *model=[self managedObjectModel];
   
   if([_stores count]==0){
    [NSException raise:NSInvalidArgumentException format:@"-[%@ %@] no persistent stores",
                 NSStringFromClass([self class]),NSStringFromSelector(_cmd)];
    return nil;
   }
   
   /* Find the first store whose configuration contains the entity. */
   for(check in _stores){
    NSString *configurationName=[check configurationName];
    NSArray  *entities=[model entitiesForConfiguration:configurationName];
        
    if([entities containsObject:entity])
     return check;
   }

   return [_stores objectAtIndex:0];
}

-(NSPersistentStore *)_persistentStoreForObject:(NSManagedObject *)object {
   return [self _persistentStoreForObjectID:[object objectID]];
}

-(NSManagedObjectID *)managedObjectIDForURIRepresentation:(NSURL *)URL {
   NSString             *scheme=[URL scheme];
   NSString             *host=[URL host];

   /* Parse the raw URI string: x-coredata://HOST/Entity/pREFERENCE.
      Verified on macOS: the reference is everything after the entity
      component with the generic "p" prefix stripped, kept VERBATIM -
      percent escapes are not decoded and a "/" inside a reference stays
      part of it (Apple returns e.g. "key%20with/slash").  A missing "p"
      (URIs written by older versions of this port) is tolerated. */
   NSString *absolute=[URL absoluteString];
   NSString *referenceObject=nil;
   NSString *entityName=nil;
   NSRange   schemeMarker=[absolute rangeOfString:@"://"];

   if(schemeMarker.location!=NSNotFound){
    NSRange hostEnd=[absolute rangeOfString:@"/" options:0 range:NSMakeRange(NSMaxRange(schemeMarker),[absolute length]-NSMaxRange(schemeMarker))];

    if(hostEnd.location!=NSNotFound){
     NSString *pathPart=[absolute substringFromIndex:NSMaxRange(hostEnd)];
     NSRange   entityEnd=[pathPart rangeOfString:@"/"];

     if(entityEnd.location!=NSNotFound){
      entityName=[[pathPart substringToIndex:entityEnd.location] stringByRemovingPercentEncoding];
      referenceObject=[pathPart substringFromIndex:NSMaxRange(entityEnd)];

      if([referenceObject hasPrefix:@"p"])
       referenceObject=[referenceObject substringFromIndex:1];
     }
    }
   }
   NSManagedObjectModel *model=[self managedObjectModel];
   NSEntityDescription  *entity=[[model entitiesByName] objectForKey:entityName];
   NSPersistentStore    *store=[self _persistentStoreWithIdentifier:host];

   if([store isKindOfClass:[NSIncrementalStore class]])
    return [[(NSIncrementalStore *)store newObjectIDForEntity:entity referenceObject:referenceObject] autorelease];

   return [(NSAtomicStore *)store objectIDForEntity:entity referenceObject:referenceObject];
}

@end
