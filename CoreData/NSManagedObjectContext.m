/* Copyright (c) 2008 Dan Knapp
   Portions Copyright (c) Christopher J. W. Lloyd / Cocotron Project (https://github.com/cjwl/cocotron)

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import <CoreData/NSManagedObjectContext.h>
#include <dispatch/dispatch.h>
#import <CoreData/NSManagedObjectModel.h>
#import <CoreData/NSFetchRequest.h>
#import "NSFetchRequest-Private.h"
#import <CoreData/NSManagedObject.h>
#import <CoreData/NSPersistentStore.h>
#import "NSManagedObject-Private.h"
#import "NSManagedObjectID-Private.h"
#import "NSEntityDescription-Private.h"
#import <CoreData/NSEntityDescription.h>
#import <CoreData/NSAtomicStore.h>
#import <CoreData/NSIncrementalStore.h>
#import <CoreData/NSIncrementalStoreNode.h>
#import <CoreData/NSSaveChangesRequest.h>
#import <CoreData/NSAsynchronousFetchRequest.h>
#import <CoreData/NSBatchInsertRequest.h>
#import <CoreData/NSBatchUpdateRequest.h>
#import <CoreData/NSBatchDeleteRequest.h>
#import <CoreData/NSPersistentStoreResult.h>
#import "NSPersistentStoreResult-Private.h"
#import <CoreData/CoreDataErrors.h>
#import <Foundation/NSProgress.h>
#import <CoreData/NSMergePolicy.h>
#import <CoreData/NSAttributeDescription.h>
#import <CoreData/NSRelationshipDescription.h>
#import <CoreData/NSExpressionDescription.h>
#import <CoreData/NSAtomicStoreCacheNode.h>
#import <Foundation/NSExpression.h>
#import "NSPersistentStoreCoordinator-Private.h"
#import "CDRowCache.h"
#import "CDObjectConstants-Private.h"
#import "CDBatchFaultingArray.h"
#import <Foundation/NSUndoManager.h>
#import <Foundation/NSNull.h>
#import "CoreDataUtilities.h"

/* The notifications' names and their keys have Apple's values, not the
   constants' names, so that code which matches them by string (AppKit's
   controllers in gnustep-gui, which cannot link Core Data) works with both. */
NSString * const NSManagedObjectContextWillSaveNotification=@"NSManagingContextWillSaveChangesNotification";
NSString * const NSManagedObjectContextDidSaveNotification=@"NSManagingContextDidSaveChangesNotification";
NSString * const NSManagedObjectContextObjectsDidChangeNotification=@"NSObjectsChangedInManagingContextNotification";

NSString * const NSInsertedObjectsKey=@"inserted";
NSString * const NSUpdatedObjectsKey=@"updated";
NSString * const NSDeletedObjectsKey=@"deleted";
NSString * const NSRefreshedObjectsKey=@"refreshed";
NSString * const NSInvalidatedObjectsKey=@"invalidated";
NSString * const NSInvalidatedAllObjectsKey=@"invalidatedAll";

NSString * const NSManagedObjectContextDidSaveObjectIDsNotification=@"NSManagedObjectContextDidSaveObjectIDsNotification";

NSString * const NSInsertedObjectIDsKey=@"inserted_objectIDs";
NSString * const NSUpdatedObjectIDsKey=@"updated_objectIDs";
NSString * const NSDeletedObjectIDsKey=@"deleted_objectIDs";

@interface NSAtomicStore(private)
-(void)_uniqueObjectID:(NSManagedObjectID *)objectID;
-(void)_removeCacheNodes:(NSSet *)cacheNodes;
@end

@interface NSIncrementalStore(private)
-(void)_uniqueObjectID:(NSManagedObjectID *)objectID;
@end

@interface NSMergeConflict(private)
-(void)_setObjectSnapshot:(NSDictionary *)snapshot;
@end

/* The object a havingPredicate is evaluated against.  Column keys
   (grouped columns and expression-description names) answer with the
   assembled row's value; any other key path answers with the array of
   that key path's non-null values across the group's rows, so an
   aggregate expression in the predicate - Apple's required form,
   count:(name) > 1 - computes over the group exactly like SQL's
   HAVING COUNT(name). */
@interface CDGroupRow : NSObject {
   NSDictionary *_row;
   NSArray      *_group;
}
@end

@implementation CDGroupRow

-initWithRow:(NSDictionary *)row group:(NSArray *)group {
   _row=[row retain];
   _group=[group retain];
   return self;
}

-(void)dealloc {
   [_row release];
   [_group release];
   [super dealloc];
}

-(id)valueForKey:(NSString *)key {
   id value=[_row objectForKey:key];

   if(value!=nil)
    return value;

   NSMutableArray *values=[NSMutableArray array];

   for(NSDictionary *snapshot in _group){
    id snapshotValue=[snapshot valueForKey:key];

    if(snapshotValue!=nil && snapshotValue!=[NSNull null])
     [values addObject:snapshotValue];
   }
   return values;
}

@end

/* --- Queue confinement via libdispatch -----------------------------

   Queue-confined contexts sit directly on libdispatch, matching Apple:
   a private-queue context owns a serial dispatch queue, a main-queue
   context targets the main dispatch queue.  (On GNUstep this makes
   swift-corelibs-libdispatch a dependency of the framework, and
   gnustep-base must be built with its run-loop integration so the
   main queue drains from NSRunLoop - see docs/GNUSTEP-SETUP.md.)

   Reentrancy detection for performBlockAndWait: each private queue
   carries its context as a queue-specific value under one global key,
   so "am I already on this context's queue?" is one
   dispatch_get_specific away.  Main-queue contexts are bound to the
   main thread itself, so the check there is -isMainThread.

   Blocks submitted through performBlock: capture and thereby retain
   the context, matching Apple's guarantee that a context stays alive
   until its pending blocks have run. */

static char CDContextQueueSpecificKey;

/* A store may answer this to say it can produce dictionary rows - grouped
   or aggregated ones included - itself.  Declared here so the compiler
   knows the selector; it is asked for with respondsToSelector:, so no
   store is required to have it. */
@interface NSObject (CDDictionaryRequestShaping)
-(BOOL)_canShapeDictionaryRequest:(NSFetchRequest *)request;
@end

@implementation NSManagedObjectContext

-init {
   _lock=[[NSLock alloc] init];
   _storeCoordinator=nil;
   /* No undo manager by default, matching Apple since macOS 10.12 /
      iOS: undo support costs a pre-change snapshot per mutation, so it
      is opt-in via -setUndoManager:. */
   _undoManager=nil;
   _undoEventOldValues=NSCreateMapTable(NSObjectMapKeyCallBacks,NSObjectMapValueCallBacks,0);
   _undoEventInserted=[[NSMutableArray alloc] init];
   _undoEventDeleted=[[NSMutableArray alloc] init];
   _undoRegistrationDisabled=0;
   /* As Apple's: weakly - an object nothing else holds goes away with its
      row (see -setRetainsRegisteredObjects:). */
   _registeredObjects=[[NSHashTable alloc] initWithOptions:NSPointerFunctionsWeakMemory|NSPointerFunctionsObjectPointerPersonality capacity:0];
   _retainedObjects=nil;
   _insertedObjects=[[NSMutableSet alloc] init];
   _updatedObjects=[[NSMutableSet alloc] init];
   _deletedObjects=[[NSMutableSet alloc] init];
   _pendingInsertedObjects=[[NSMutableSet alloc] init];
   _pendingUpdatedObjects=[[NSMutableSet alloc] init];
   _pendingDeletedObjects=[[NSMutableSet alloc] init];
   _pendingRefreshedObjects=[[NSMutableSet alloc] init];
   
   _objectIdToObject=[[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsStrongMemory|NSPointerFunctionsObjectPersonality
                                                valueOptions:NSPointerFunctionsWeakMemory|NSPointerFunctionsObjectPointerPersonality
                                                    capacity:0];
   _requestedProcessPendingChanges = NO;
   _processingPendingChanges = 0;
   _deletionsToPropagate=[[NSMutableSet alloc] init];
   _mergedDeletions=[[NSMutableSet alloc] init];
   /* Apple's default: a deletion's rules are applied as the event that
      made it ends, not at the save. */
   _propagatesDeletesAtEndOfEvent = YES;
   /* Apple's default: a row the coordinator keeps fills a fault however
      old it is (-1); 0 always asks the store. */
   _stalenessInterval = -1;
   _confinedToMainThread=[NSThread isMainThread];
   _concurrencyType=NSConfinementConcurrencyType;
   _workQueue=NULL;
   _contextName=nil;
   _parentContext=nil;
   _automaticallyMergesChangesFromParent=NO;
   _parentMergeObserver=nil;
   [NSMergePolicy self]; // ensure the merge policy globals are initialized
   _mergePolicy=[NSErrorMergePolicy retain];
   return self;
}

-(instancetype)initWithConcurrencyType:(NSManagedObjectContextConcurrencyType)concurrencyType {
   self=[self init];
   if(self!=nil){
    _concurrencyType=concurrencyType;
    if(concurrencyType==NSPrivateQueueConcurrencyType){
     dispatch_queue_t queue=dispatch_queue_create("NSManagedObjectContext",DISPATCH_QUEUE_SERIAL);

     /* the queue knows its context; performBlockAndWait's reentrancy
        check reads it back with dispatch_get_specific */
     dispatch_queue_set_specific(queue,&CDContextQueueSpecificKey,self,NULL);
     _workQueue=queue;
    }
    else if(concurrencyType==NSMainQueueConcurrencyType)
     _workQueue=dispatch_get_main_queue();
   }
   return self;
}

-(NSManagedObjectContextConcurrencyType)concurrencyType {
   return _concurrencyType;
}

-(NSString *)name {
   return _contextName;
}

-(void)setName:(NSString *)value {
   value=[value copy];
   [_contextName release];
   _contextName=value;
}

-(NSString *)transactionAuthor {
   return _transactionAuthor;
}

-(void)setTransactionAuthor:(NSString *)author {
   author=[author copy];
   [_transactionAuthor release];
   _transactionAuthor=author;
}

-(NSManagedObjectContext *)parentContext {
   return _parentContext;
}

/* Rebuilds the automatic-merge subscription for the current parent /
   coordinator arrangement.  The handler block captures self as a raw
   pointer - capturing the object would retain it and the observer
   would keep the context alive forever; the observer is removed in
   dealloc before the pointer can dangle. */
-(void)_installParentMergeObserverIfNeeded {
   NSNotificationCenter *center=[NSNotificationCenter defaultCenter];

   if(_parentMergeObserver!=nil){
    [center removeObserver:_parentMergeObserver];
    [_parentMergeObserver release];
    _parentMergeObserver=nil;
   }
   if(!_automaticallyMergesChangesFromParent)
    return;

   void *unretainedSelf=(void *)self;
   id    parentObject=_parentContext;   /* nil = observe every context */

   _parentMergeObserver=[[center
       addObserverForName:NSManagedObjectContextDidSaveNotification
                   object:parentObject
                    queue:nil
               usingBlock:^(NSNotification *note){
     NSManagedObjectContext *receiver=(NSManagedObjectContext *)unretainedSelf;

     if([note object]==receiver)
      return;
     /* coordinator-parented contexts merge saves of their coordinator
        siblings; a child context observes exactly its parent */
     if(receiver->_parentContext==nil &&
        [[note object] persistentStoreCoordinator]!=[receiver persistentStoreCoordinator])
      return;

     if(receiver->_concurrencyType==NSConfinementConcurrencyType)
      [receiver mergeChangesFromContextDidSaveNotification:note];
     else
      [receiver performBlock:^{
        [receiver mergeChangesFromContextDidSaveNotification:note];
       }];
    }] retain];
}

/* A parent hop that also works when the target is a legacy
   thread-confined context (performBlockAndWait raises there; macOS
   accepts confinement contexts in a chain, so the port does too and
   runs the work inline in that case). */
-(void)_performAsChainMemberAndWait:(void (^)(void))block {
   if(_concurrencyType==NSConfinementConcurrencyType)
    block();
   else
    [self performBlockAndWait:block];
}

-(void)setParentContext:(NSManagedObjectContext *)parent {
   /* No type restriction: setting a parent on a confinement context
      does not throw on macOS (arbitrated by
      testConfinementContextsMayJoinAChain). */
   parent=[parent retain];
   [_parentContext release];
   _parentContext=parent;
   [self _installParentMergeObserverIfNeeded];
}

-(BOOL)automaticallyMergesChangesFromParent {
   return _automaticallyMergesChangesFromParent;
}

-(void)setAutomaticallyMergesChangesFromParent:(BOOL)value {
   _automaticallyMergesChangesFromParent=value;
   [self _installParentMergeObserverIfNeeded];
}

/* A "user event", per Apple's performBlock: contract: the block runs
   inside an autorelease pool and pending changes are processed when it
   finishes. */
-(void)_runQueuedEventBlock:(void (^)(void))block {
   NSAutoreleasePool *pool=[[NSAutoreleasePool alloc] init];
   block();
   [self processPendingChanges];
   [pool release];
}

-(void)_raiseIfConfinement:(SEL)selector {
   if(_concurrencyType==NSConfinementConcurrencyType)
    [NSException raise:NSInvalidArgumentException
                format:@"%@ can only be used on an NSManagedObjectContext that was created with a queue (NSMainQueueConcurrencyType or NSPrivateQueueConcurrencyType).",
                       NSStringFromSelector(selector)];
}

-(BOOL)_isOnOwnQueue {
   if(_concurrencyType==NSMainQueueConcurrencyType)
    return [NSThread isMainThread];
   return dispatch_get_specific(&CDContextQueueSpecificKey)==(void *)self;
}

-(void)performBlock:(void (^)(void))block {
   [self _raiseIfConfinement:_cmd];

   /* asynchronous even from the context's own queue, like
      dispatch_async; on a main-queue context the main queue drains
      through the run loop (gnustep-base's libdispatch integration) */
   dispatch_async((dispatch_queue_t)_workQueue,^{
     [self _runQueuedEventBlock:block];
    });
}

-(void)performBlockAndWait:(void (^)(void))block {
   [self _raiseIfConfinement:_cmd];

   /* No autorelease pool and no processPendingChanges - Apple documents
      performBlockAndWait: as providing neither.  Reentrant: on the
      context's own queue the block runs immediately (dispatch_sync
      would deadlock). */
   if([self _isOnOwnQueue]){
    block();
    return;
   }
   dispatch_sync((dispatch_queue_t)_workQueue,block);
}

-(void)dealloc {
   if(_requestedProcessPendingChanges)
    [[NSRunLoop mainRunLoop] cancelPerformSelector: @selector(_processPendingChangesForRequest)
                             target: self
                             argument: nil];

   if(_storeCoordinator!=nil)
    [[NSNotificationCenter defaultCenter] removeObserver:self name:NSPersistentStoreCoordinatorStoresDidChangeNotification object:_storeCoordinator];

   /* Undo operations target this context; leaving them behind would let
      the undo manager message a deallocated object. */
   [_undoManager removeAllActionsWithTarget:self];

   /* only private queues are owned; the main queue is global */
   if(_concurrencyType==NSPrivateQueueConcurrencyType && _workQueue!=NULL)
    dispatch_release((dispatch_queue_t)_workQueue);
   [_contextName release];
   [_transactionAuthor release];
   if(_parentMergeObserver!=nil)
    [[NSNotificationCenter defaultCenter] removeObserver:_parentMergeObserver];
   [_parentMergeObserver release];
   [_parentContext release];

   [self _unmapAll];   /* lets the coordinator's row cache go of its rows */
   [_storeCoordinator release];
   [_undoManager release];
   NSFreeMapTable(_undoEventOldValues);
   [_undoEventInserted release];
   [_undoEventDeleted release];
   [_registeredObjects release];
   [_retainedObjects release];
   [_insertedObjects release];
   [_updatedObjects release];
   [_deletedObjects release];
   [_deletionsToPropagate release];
   [_mergedDeletions release];
   [_pendingInsertedObjects release];
   [_pendingUpdatedObjects release];
   [_pendingDeletedObjects release];
   [_pendingRefreshedObjects release];
   [_objectIdToObject release];
   [_mergePolicy release];
   [_lock release];
   [super dealloc];
}

-(NSPersistentStoreCoordinator *)persistentStoreCoordinator {
   /* walks the chain: a child context reaches the root's coordinator */
   if(_storeCoordinator==nil && _parentContext!=nil)
    return [_parentContext persistentStoreCoordinator];
   return _storeCoordinator;
}

-(NSUndoManager *)undoManager {
    return _undoManager;
}

-(BOOL)retainsRegisteredObjects {
    return _retainsRegisteredObjects;
}

-(BOOL)propagatesDeletesAtEndOfEvent {
    return _propagatesDeletesAtEndOfEvent;
}

-(NSTimeInterval)stalenessInterval {
    return _stalenessInterval;
}

-mergePolicy {
    return _mergePolicy;
}

-(void)_discardPendingChangeNotifications {
   _deletedSinceProcessing=NO;
   [_pendingInsertedObjects removeAllObjects];
   [_pendingUpdatedObjects removeAllObjects];
   [_pendingDeletedObjects removeAllObjects];
   [_pendingRefreshedObjects removeAllObjects];
}

-(void)persistentStoresDidChange:(NSNotification *)note {
   NSArray *stores=[[note userInfo] objectForKey:NSRemovedPersistentStoresKey];
      
   for(NSPersistentStore *store in stores){
    NSArray *allObjects=NSAllMapTableValues(_objectIdToObject);

    for(NSManagedObject *check in allObjects){
     NSManagedObjectID *objectID=[check objectID];
        
     if([objectID persistentStore]==store){
      [_registeredObjects removeObject:check];
      [_retainedObjects removeObject:check];
      [_insertedObjects removeObject:check];
      [_updatedObjects removeObject:check];
      [_deletedObjects removeObject:check];
      [_pendingInsertedObjects removeObject:check];
      [_pendingUpdatedObjects removeObject:check];
      [_pendingDeletedObjects removeObject:check];
      [_pendingRefreshedObjects removeObject:check];
      [self _unmapID:objectID];
     }
    }
   }
}


-(void)setPersistentStoreCoordinator:(NSPersistentStoreCoordinator *)value {
   if(_storeCoordinator!=nil)
    [[NSNotificationCenter defaultCenter] removeObserver:self name:NSPersistentStoreCoordinatorStoresDidChangeNotification object:_storeCoordinator];
    
   value=[value retain];
   [_storeCoordinator release];
   _storeCoordinator=value;

   if(_storeCoordinator!=nil)
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(persistentStoresDidChange:) name:NSPersistentStoreCoordinatorStoresDidChangeNotification object:_storeCoordinator];
}

-(void)setUndoManager:(NSUndoManager *)value {
   if(value==_undoManager)
    return;

   /* Operations already registered target this context and would apply
      stale state if replayed by an orphaned manager. */
   [_undoManager removeAllActionsWithTarget:self];
   [self _clearUndoEventCapture];

   value=[value retain];
   [_undoManager release];
   _undoManager=value;
}

/* As Apple's: decided while the context has no objects (after -reset),
   since it says what holds every one of them. */
-(void)setRetainsRegisteredObjects:(BOOL)value {
   if((value?YES:NO)==_retainsRegisteredObjects)
    return;
   if([_registeredObjects count]>0)
    [NSException raise:NSInternalInconsistencyException
                format:@"An NSManagedObjectContext's retain policy cannot be changed while it has registered objects.  Trying using reset() first."];
   _retainsRegisteredObjects=value?YES:NO;
   if(_retainsRegisteredObjects)
    _retainedObjects=[[NSMutableSet alloc] init];
   else {
    [_retainedObjects release];
    _retainedObjects=nil;
   }
}

-(void)setPropagatesDeletesAtEndOfEvent:(BOOL)value {
   _propagatesDeletesAtEndOfEvent=value;
}

-(void)setStalenessInterval:(NSTimeInterval)value {
   _stalenessInterval=value;
}

-(void)setMergePolicy:value {
   value=[value retain];
   [_mergePolicy release];
   _mergePolicy=value;
}

/* Each a snapshot, as Apple's are: a caller may change the context while it
   enumerates one (a will-save observer that inserts or deletes), which the
   context's own sets do not allow. */
-(NSSet *)registeredObjects {
  return [NSSet setWithArray:[_registeredObjects allObjects]];
}

-(NSSet *)insertedObjects {
    return [[_insertedObjects copy] autorelease];
}

-(NSSet *)updatedObjects {
   /* As Apple's: the objects saved before that have changes not saved
      yet. One inserted since the last save is the inserted objects',
      however it has changed since (the save sends it with them); the
      context's own bookkeeping keeps it in _updatedObjects too. */
   NSMutableSet *updated=[NSMutableSet setWithSet:_updatedObjects];

   [updated minusSet:_insertedObjects];
   return updated;
}

-(NSSet *)deletedObjects {
   return [[_deletedObjects copy] autorelease];
}

-(BOOL)_hasInsertedObject:(NSManagedObject *)object {
   return [_insertedObjects containsObject:object];
}

-(BOOL)_hasUpdatedObject:(NSManagedObject *)object {
   return [_updatedObjects containsObject:object];
}

-(BOOL)_hasDeletedObject:(NSManagedObject *)object {
   return [_deletedObjects containsObject:object];
}

-(BOOL)hasChanges {
   /* Matching Apple: YES while there are unsaved inserted, deleted or
      updated objects.  Note that a change made behind KVC's back (such
      as mutating a mutable transformable value in place) is invisible
      here. */
   return [_insertedObjects count]>0 || [_updatedObjects count]>0 ||
          [_deletedObjects count]>0;
}

-(void)lock {
   [_lock lock];
}

-(void)unlock {
   [_lock unlock];
}

-(BOOL)tryLock {
   return [_lock tryLock];
}

-(void)undo {
   [self processPendingChanges];
   [_undoManager undo];
}


-(void)redo {
   [self processPendingChanges];
   [_undoManager redo];
}


-(void)reset {
   /* Registered undo operations reference objects this context is about
      to forget.  removeAllActions (not just ...WithTarget:) also clears
      the automatic event group NSUndoManager holds open between run
      loop turns. */
   [_undoManager removeAllActions];
   [self _clearUndoEventCapture];

   NSMutableArray *invalidated=[NSMutableArray arrayWithCapacity:[_registeredObjects count]];

   for(NSManagedObject *object in [_registeredObjects allObjects])
    [invalidated addObject:[object objectID]];

   [_registeredObjects removeAllObjects];
   [_retainedObjects removeAllObjects];
   [_insertedObjects removeAllObjects];
   [_updatedObjects removeAllObjects];
   [_deletedObjects removeAllObjects];
   [_deletionsToPropagate removeAllObjects];
   [_mergedDeletions removeAllObjects];
   [self _discardPendingChangeNotifications];
   [self _unmapAll];

   /* As Apple's does, at once and whether or not there was anything: the
      IDs of every object the context had, which it has now forgotten (an
      array controller empties its content on it).  Changes still pending
      are not reported. */
   [[NSNotificationCenter defaultCenter] postNotificationName:NSManagedObjectContextObjectsDidChangeNotification
                                                       object:self
                                                     userInfo:[NSDictionary dictionaryWithObject:invalidated forKey:NSInvalidatedAllObjectsKey]];
}


-(void)rollback {
   NSSet *undoneInsertions,*undoneDeletions,*reverted;

   /* As Apple's does: what was pending is told first, as processing it
      would, so that the rollback is told of against it. */
   [self processPendingChanges];
   undoneInsertions=[self insertedObjects];
   undoneDeletions=[self deletedObjects];
   reverted=[self updatedObjects];

   /* Apple documents -rollback as removing EVERYTHING from the undo
      stack (removeAllActions, which also clears the automatic event
      group held open between run loop turns). */
   [_undoManager removeAllActions];
   [self _clearUndoEventCapture];

   for(NSManagedObject *object in [_registeredObjects allObjects]){
    [object _discardChangedValues];
    [object _invalidateCommittedValues];
   }

   for(NSManagedObject *inserted in [[_insertedObjects copy] autorelease]){
    [_registeredObjects removeObject:inserted];
    [_retainedObjects removeObject:inserted];
    [self _unmapID:[inserted objectID]];
   }

   [_insertedObjects removeAllObjects];
   [_updatedObjects removeAllObjects];
   [_deletedObjects removeAllObjects];
   [_deletionsToPropagate removeAllObjects];
   [_mergedDeletions removeAllObjects];
   [self _discardPendingChangeNotifications];

   /* What it undid, as Apple's tells it: the objects it inserted as
      deleted, those it deleted as inserted (registered again), those it
      changed as updated (as saved again).  An array controller showing
      the context's objects drops what was inserted on it. */
   if([undoneInsertions count]>0 || [undoneDeletions count]>0 || [reverted count]>0){
    NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];

    if([undoneInsertions count]>0)
     [userInfo setObject:undoneInsertions forKey:NSDeletedObjectsKey];
    if([undoneDeletions count]>0)
     [userInfo setObject:undoneDeletions forKey:NSInsertedObjectsKey];
    if([reverted count]>0)
     [userInfo setObject:reverted forKey:NSUpdatedObjectsKey];
    [[NSNotificationCenter defaultCenter] postNotificationName:NSManagedObjectContextObjectsDidChangeNotification
                                                        object:self
                                                      userInfo:userInfo];
   }
}

-(NSAtomicStoreCacheNode *)_cacheNodeForObjectID:(NSManagedObjectID *)objectID {
   NSAtomicStoreCacheNode *result=nil;
   NSPersistentStoreCoordinator *lockedCoordinator=
       (_parentContext==nil)?[self persistentStoreCoordinator]:nil;

   [lockedCoordinator lock];
   result=[self _coordinatorLocked_cacheNodeForObjectID:objectID];
   [lockedCoordinator unlock];
   return result;
}

-(NSAtomicStoreCacheNode *)_coordinatorLocked_cacheNodeForObjectID:(NSManagedObjectID *)objectID {
   NSAtomicStore *store=(NSAtomicStore *)[_storeCoordinator _persistentStoreForObjectID:objectID];

   return [store cacheNodeForObjectID:objectID];
}

-(NSManagedObject *)objectRegisteredForID:(NSManagedObjectID *)objectID {
   return NSMapGet(_objectIdToObject,objectID);
}

/* The object of objectID, mapped, and the coordinator's row cache told
   that this context holds it - a root context's, with a permanent ID:
   a child's rows come from its parent, and a temporary ID has none.
   Only the rows of the framework's own stores (CDRowPrefetchingStores,
   whose fetches refresh the cache) are kept: as Apple's coordinator does
   for its SQLite store alone, asking any other incremental store for
   every fault and every refresh. */
-(BOOL)_holdsRowsOfObjectID:(NSManagedObjectID *)objectID {
   NSPersistentStore *store=[objectID persistentStore];

   return _parentContext==nil && _storeCoordinator!=nil && ![objectID isTemporaryID] &&
          [store respondsToSelector:@selector(_rowsForObjectIDs:)] &&
          [store respondsToSelector:@selector(_writeGeneration)];
}

/* The object holds its row while it is mapped (and lets go when it goes
   away, the map holding it weakly). */
-(void)_mapObject:(NSManagedObject *)object forID:(NSManagedObjectID *)objectID {
   if([self _holdsRowsOfObjectID:objectID])
    [object _holdRowInCache:[_storeCoordinator _rowCache]];
   NSMapInsert(_objectIdToObject,objectID,object);
}

-(void)_unmapID:(NSManagedObjectID *)objectID {
   NSManagedObject *object=NSMapGet(_objectIdToObject,objectID);

   if(object==nil)
    return;
   [objectID retain];   /* the map may hold the last reference */
   NSMapRemove(_objectIdToObject,objectID);
   [object _letGoOfRow];
   [objectID release];
}

-(void)_unmapAll {
   if(_objectIdToObject==nil)
    return;
   for(NSManagedObject *object in NSAllMapTableValues(_objectIdToObject))
    [object _letGoOfRow];
   NSResetMapTable(_objectIdToObject);
}

-(void)_registerObject:(NSManagedObject *)object {
   [_registeredObjects addObject:object];
   [_retainedObjects addObject:object];
   [self _mapObject:object forID:[object objectID]];

   /* Not observed: the object tells this context of its changes itself
      (-_object:didChangeValueForKey:). */
}


-(NSManagedObject *)objectWithID:(NSManagedObjectID *)objectID {
   NSManagedObject *result=NSMapGet(_objectIdToObject,objectID);

   if(result==nil){
    /* The caller's to keep: the context holds it weakly. */
    result=[[[NSManagedObject alloc] initWithObjectID:objectID managedObjectContext:self] autorelease];
    [self _registerObject:result];
   }
   
   return result;
}

/* --- NSDictionaryResultType shaping ------------------------------- */

enum {
   CDColumnAttribute,
   CDColumnRelationship,
   CDColumnExpression,
   CDColumnAggregate
};

static NSString *CDStrippedFunctionName(NSString *name){
   return [name hasSuffix:@":"]?[name substringToIndex:[name length]-1]:name;
}

/* Recognizes count:/sum:/min:/max:/average: over a single key path;
   returns the canonical function name and the key path, or nil. */
static NSString *CDAggregateFunction(NSExpression *expression,NSString **keyPathOut){
   if([expression expressionType]!=NSFunctionExpressionType)
    return nil;

   NSString *name=CDStrippedFunctionName([expression function]);

   if([name isEqualToString:@"avg"])
    name=@"average";
   if(!([name isEqualToString:@"count"] || [name isEqualToString:@"sum"] ||
        [name isEqualToString:@"min"] || [name isEqualToString:@"max"] ||
        [name isEqualToString:@"average"]))
    return nil;

   NSArray *arguments=[expression arguments];

   if([arguments count]!=1 ||
      [(NSExpression *)[arguments objectAtIndex:0] expressionType]!=NSKeyPathExpressionType)
    return nil;

   if(keyPathOut!=NULL)
    *keyPathOut=[[arguments objectAtIndex:0] keyPath];
   return name;
}

/* An atomic store evaluates a fetch's predicate against its cache nodes,
   where a relationship's value is a node: a row there is its node. */
static id CDCacheNodeForObjectID(NSManagedObjectID *objectID,void *store){
   if([objectID persistentStore]!=(NSPersistentStore *)store)
    return nil;
   return [(NSAtomicStore *)store cacheNodeForObjectID:objectID];
}

/* A relationship value in a snapshot may be a managed object (committed
   values), a cache node (atomic property caches), or already an object
   ID; dictionary rows carry the object ID, as on Apple. */
static id CDObjectIDFromRelationshipValue(id value){
   if([value isKindOfClass:[NSManagedObjectID class]])
    return value;
   if([value isKindOfClass:[NSManagedObject class]])
    return [(NSManagedObject *)value objectID];
   if([value isKindOfClass:[NSAtomicStoreCacheNode class]])
    return [(NSAtomicStoreCacheNode *)value objectID];
   return nil;
}

static id CDSnapshotValueForKeyPath(NSDictionary *snapshot,NSString *keyPath){
   id value=[snapshot valueForKeyPath:keyPath];

   return (value==[NSNull null])?nil:value;
}

/* Collects everything a key path reaches, one entry per row reached.

   A key path that crosses a to-many fans out - count:(friends) is how many
   friends there are, sum:(employees.age) adds up as many ages as there are
   employees - so the walk is done by hand rather than with
   -valueForKeyPath:, which answers a set for a set and would fold two
   employees of the same age into one value. */
static void CDCollectKeyPathValues(id value,NSArray *segments,NSUInteger index,NSMutableArray *into){
   if(value==nil || value==[NSNull null])
    return;

   if([value isKindOfClass:[NSSet class]] || [value isKindOfClass:[NSArray class]] || [value isKindOfClass:[NSOrderedSet class]]){
    for(id member in value)
     CDCollectKeyPathValues(member,segments,index,into);
    return;
   }

   if(index>=[segments count]){
    [into addObject:value];
    return;
   }

   CDCollectKeyPathValues([value valueForKey:[segments objectAtIndex:index]],segments,index+1,into);
}

static id CDAggregateValue(NSString *function,NSString *keyPath,NSArray *snapshots){
   NSMutableArray *values=[NSMutableArray array];
   NSArray        *segments=[keyPath componentsSeparatedByString:@"."];

   for(NSDictionary *snapshot in snapshots)
    CDCollectKeyPathValues(snapshot,segments,0,values);

   if([function isEqualToString:@"count"])
    return [NSNumber numberWithUnsignedInteger:[values count]];
   if([values count]==0)
    return nil;
   if([function isEqualToString:@"sum"])
    return [values valueForKeyPath:@"@sum.self"];
   if([function isEqualToString:@"min"])
    return [values valueForKeyPath:@"@min.self"];
   if([function isEqualToString:@"max"])
    return [values valueForKeyPath:@"@max.self"];
   if([function isEqualToString:@"average"])
    return [values valueForKeyPath:@"@avg.self"];
   return nil;
}

/* YES when the request's dictionary shaping goes beyond plain attribute
   columns - grouping, a having filter, expression columns, or
   relationship columns - and must therefore be done by the context
   rather than passed through to a store. */
/* Whether the rows this request asks for stand one-to-one with the
   objects behind them.  Grouping collapses several into one, and an
   aggregate without grouping collapses all of them into one; in either
   case a row's keys - the grouped columns and the expression
   descriptions' names - are the only things it can be sorted by, and
   they do not exist until the rows are built. */
/* The relationships an aggregate's key path starts with.

   A raw row snapshot answers a to-many with an unfired fault and a to-one
   with an object ID, and neither can be walked any further, so these are
   filled in from the managed object - firing exactly the faults the request
   needs and no others. */
/* A row snapshot with the named relationships resolved to their objects,
   so that a key path can be walked through them. */
-(NSDictionary *)_snapshotOf:(NSManagedObject *)object relationships:(NSSet *)relationships {
   NSDictionary *snapshot=[object _committedValues];

   if([relationships count]==0)
    return snapshot;

   NSMutableDictionary *filled=[[snapshot mutableCopy] autorelease];

   for(NSString *name in relationships){
    id value=[object valueForKey:name];

    [filled setObject:(value!=nil)?value:(id)[NSNull null] forKey:name];
   }

   return filled;
}

/* The relationships a dictionary request's key paths go through - those
   of its aggregates, and those it groups by or fetches (manager.name) -
   whose snapshot values have to be the related objects for the key path
   to be read on. */
-(NSSet *)_relationshipsReachedByKeyPaths:(NSFetchRequest *)request {
   NSMutableSet *names=[NSMutableSet set];
   NSDictionary *relationships=[[request entity] relationshipsByName];
   NSMutableArray *keyPaths=[NSMutableArray array];

   for(id property in [request propertiesToFetch]){
    if([property isKindOfClass:[NSString class]]){
     [keyPaths addObject:property];
     continue;
    }
    if(![property isKindOfClass:[NSExpressionDescription class]])
     continue;

    NSExpression *expression=[(NSExpressionDescription *)property expression];
    NSString     *keyPath=nil;

    if([expression expressionType]==NSKeyPathExpressionType)
     [keyPaths addObject:[expression keyPath]];
    else if(CDAggregateFunction(expression,&keyPath)!=nil){
     /* count:(reports) reads the relationship itself. */
     NSString *first=[[keyPath componentsSeparatedByString:@"."] objectAtIndex:0];

     if([relationships objectForKey:first]!=nil)
      [names addObject:first];
    }
   }

   for(id property in [request propertiesToGroupBy]){
    if([property isKindOfClass:[NSString class]])
     [keyPaths addObject:property];
    else if([property isKindOfClass:[NSExpressionDescription class]] &&
            [[(NSExpressionDescription *)property expression] expressionType]==NSKeyPathExpressionType)
     [keyPaths addObject:[[(NSExpressionDescription *)property expression] keyPath]];
   }

   for(NSString *keyPath in keyPaths){
    NSArray *segments=[keyPath componentsSeparatedByString:@"."];

    if([segments count]>1 && [relationships objectForKey:[segments objectAtIndex:0]]!=nil)
     [names addObject:[segments objectAtIndex:0]];
   }

   return names;
}

-(BOOL)_dictionaryRequestReshapesRows:(NSFetchRequest *)request {
   if([[request propertiesToGroupBy] count]>0)
    return YES;

   /* A sort by an expression description's name - "the nearest first",
      by the distance a row carries - is a name on a row, not a key on any
      object, so it too is taken once the rows exist. */
   for(NSSortDescriptor *descriptor in [request sortDescriptors])
    for(id property in [request propertiesToFetch])
     if([property isKindOfClass:[NSExpressionDescription class]] &&
        [[(NSExpressionDescription *)property name] isEqualToString:[descriptor key]])
      return YES;

   for(id property in [request propertiesToFetch])
    if([property isKindOfClass:[NSExpressionDescription class]]){
     NSExpression *expression=[(NSExpressionDescription *)property expression];

     if([expression expressionType]==NSFunctionExpressionType){
      NSString *function=[expression function];

      if([function isEqualToString:@"count:"] || [function isEqualToString:@"sum:"] ||
         [function isEqualToString:@"min:"] || [function isEqualToString:@"max:"] ||
         [function isEqualToString:@"average:"])
       return YES;
     }
    }

   return NO;
}

-(BOOL)_dictionaryRequestNeedsContextShaping:(NSFetchRequest *)request {
   if([[request propertiesToGroupBy] count]>0 || [request havingPredicate]!=nil)
    return YES;

   for(id property in [request propertiesToFetch]){
    if([property isKindOfClass:[NSExpressionDescription class]] ||
       [property isKindOfClass:[NSRelationshipDescription class]])
     return YES;
    if([property isKindOfClass:[NSString class]] &&
       [[[request entity] relationshipsByName] objectForKey:property]!=nil)
     return YES;
   }
   return NO;
}

/* Builds NSDictionaryResultType rows from saved snapshots (cache-node
   property caches or committed-value dictionaries).

   Columns come from propertiesToFetch - attribute names or
   descriptions, to-one relationships (the row carries the related
   object's ID), and NSExpressionDescriptions (the row carries the
   expression's value under the description's name; aggregates
   [count:/sum:/min:/max:/average: of a key path] compute over the
   row group).  A to-many relationship column raises, as on Apple.
   With no propertiesToFetch, every attribute of the entity is a
   column.

   When propertiesToGroupBy is set the snapshots are grouped by those
   values and one row per group is returned; havingPredicate then
   filters the assembled rows ("the predicate will be run after",
   requiring propertiesToGroupBy).  Aggregate columns with no grouping
   collapse everything into a single row.  Otherwise one row per
   snapshot, with returnsDistinctResults collapsing equal rows in
   order.  Rows here are unwindowed - the caller applies
   fetchOffset/fetchLimit to the returned rows, matching SQL LIMIT
   applying after grouping and DISTINCT. */
-(NSArray *)_dictionaryResultsForRequest:(NSFetchRequest *)request snapshots:(NSArray *)snapshots {
   NSMutableArray *columnNames=[NSMutableArray array];
   NSMutableArray *columnKinds=[NSMutableArray array];
   NSMutableArray *columnExpressions=[NSMutableArray array]; /* NSNull for non-expression columns */
   NSArray        *properties=[request propertiesToFetch];
   NSDictionary   *relationships=[[request entity] relationshipsByName];
   BOOL            hasAggregates=NO;

   if([properties count]>0){
    for(id property in properties){
     if([property isKindOfClass:[NSExpressionDescription class]]){
      NSExpression *expression=[(NSExpressionDescription *)property expression];
      NSString     *aggregateKeyPath=nil;
      BOOL          aggregate=(CDAggregateFunction(expression,&aggregateKeyPath)!=nil);

      [columnNames addObject:[(NSExpressionDescription *)property name]];
      [columnKinds addObject:[NSNumber numberWithInt:aggregate?CDColumnAggregate:CDColumnExpression]];
      [columnExpressions addObject:expression];
      if(aggregate)
       hasAggregates=YES;
      continue;
     }

     NSString *name=[property isKindOfClass:[NSString class]]?property:[(NSPropertyDescription *)property name];
     NSRelationshipDescription *relationship=[relationships objectForKey:name];

     if(relationship!=nil){
      if([relationship isToMany])
       [NSException raise:NSInvalidArgumentException
                   format:@"Invalid to-many relationship in setPropertiesToFetch: (%@)",name];
      [columnNames addObject:name];
      [columnKinds addObject:[NSNumber numberWithInt:CDColumnRelationship]];
      [columnExpressions addObject:[NSNull null]];
      continue;
     }

     [columnNames addObject:name];
     [columnKinds addObject:[NSNumber numberWithInt:CDColumnAttribute]];
     [columnExpressions addObject:[NSNull null]];
    }
   }
   else {
    for(NSString *name in [[[[request entity] attributesByName] allKeys] sortedArrayUsingSelector:@selector(compare:)]){
     [columnNames addObject:name];
     [columnKinds addObject:[NSNumber numberWithInt:CDColumnAttribute]];
     [columnExpressions addObject:[NSNull null]];
    }
   }

   /* Group membership: each element of groups is the array of snapshots
      the row is built from - one group per distinct groupBy tuple, one
      group per snapshot without grouping, or a single all-rows group
      for ungrouped aggregates. */
   NSArray *groupBy=[request propertiesToGroupBy];
   NSMutableArray *groups=[NSMutableArray array];

   if([groupBy count]>0){
    NSMutableArray *groupKeys=[NSMutableArray array]; /* parallel, first-seen order */

    for(NSDictionary *snapshot in snapshots){
     NSMutableArray *key=[NSMutableArray array];

     for(id property in groupBy){
      id value=nil;

      if([property isKindOfClass:[NSExpressionDescription class]])
       value=[[(NSExpressionDescription *)property expression] expressionValueWithObject:snapshot context:nil];
      else {
       NSString *name=[property isKindOfClass:[NSString class]]?property:[(NSPropertyDescription *)property name];

       value=CDSnapshotValueForKeyPath(snapshot,name);
      }
      [key addObject:(value!=nil)?value:[NSNull null]];
     }

     NSUInteger index=[groupKeys indexOfObject:key];

     if(index==NSNotFound){
      [groupKeys addObject:key];
      [groups addObject:[NSMutableArray arrayWithObject:snapshot]];
     }
     else
      [[groups objectAtIndex:index] addObject:snapshot];
    }
   }
   else if(hasAggregates)
    [groups addObject:snapshots];
   else {
    for(NSDictionary *snapshot in snapshots)
     [groups addObject:[NSArray arrayWithObject:snapshot]];
   }

   NSPredicate    *having=[request havingPredicate];
   NSMutableArray *result=[NSMutableArray array];
   BOOL            perRow=([groupBy count]==0 && !hasAggregates);

   for(NSArray *group in groups){
    NSDictionary        *first=[group count]>0?[group objectAtIndex:0]:nil;
    NSMutableDictionary *row=[NSMutableDictionary dictionary];
    NSUInteger           i,count=[columnNames count];

    for(i=0;i<count;i++){
     NSString *name=[columnNames objectAtIndex:i];
     id        value=nil;

     switch([[columnKinds objectAtIndex:i] intValue]){

      case CDColumnAttribute:
       value=CDSnapshotValueForKeyPath(first,name);
       if([value isKindOfClass:[NSAtomicStoreCacheNode class]] ||
          [value isKindOfClass:[NSSet class]] || [value isKindOfClass:[NSArray class]] ||
          [value isKindOfClass:[NSManagedObjectID class]] ||
          [value isKindOfClass:[NSManagedObject class]])
        value=nil; /* stray relationship value under an attribute-style column */
       break;

      case CDColumnRelationship:
       value=CDObjectIDFromRelationshipValue([first objectForKey:name]);
       break;

      case CDColumnExpression:
       value=[[columnExpressions objectAtIndex:i] expressionValueWithObject:first context:nil];
       if(value==[NSNull null])
        value=nil;
       break;

      case CDColumnAggregate: {
       NSString *keyPath=nil;
       NSString *function=CDAggregateFunction([columnExpressions objectAtIndex:i],&keyPath);

       value=CDAggregateValue(function,keyPath,group);
       break;
      }
     }

     if(value!=nil)
      [row setObject:value forKey:name];
    }

    if(having!=nil){
     CDGroupRow *evaluationRow=[[[CDGroupRow alloc] initWithRow:row group:group] autorelease];

     if(![having evaluateWithObject:evaluationRow])
      continue;
    }
    if(perRow && [request returnsDistinctResults] && [result containsObject:row])
     continue;

    [result addObject:row];
   }

   return result;
}

/* Applies the request's object-realization options to an object-result
   array: returnsObjectsAsFaults NO realizes every returned fault, and
   relationshipKeyPathsForPrefetching is fulfilled by walking each key
   path (for incremental stores this drives newValueForRelationship
   during the fetch instead of at first access), on the objects whose
   entity has its first relationship: one may be a subentity's, as
   Apple's are when it deletes an object.  Used on results the context
   shaped itself; a store handling a pass-through request is
   responsible for its own options. */
-(void)_finalizeFetchedObjects:(NSArray *)objects request:(NSFetchRequest *)request {
   /* A batched answer finalizes each batch as it reads it. */
   if([request resultType]!=NSManagedObjectResultType || [objects respondsToSelector:@selector(_finalizesItsBatches)])
    return;

   BOOL     realize=![request returnsObjectsAsFaults];
   NSArray *keyPaths=[request relationshipKeyPathsForPrefetching];

   if(!realize && [keyPaths count]==0)
    return;

   for(NSManagedObject *object in objects){
    if(realize && [object isFault])
     [object _committedValues]; /* fires the row fault; to-many stay lazy */

    for(NSString *keyPath in keyPaths)
     [self _prefetchKeys:[keyPath componentsSeparatedByString:@"."] ofObject:object];
   }
}

/* Walks a prefetched key path from object one relationship at a time,
   each only where the object reached has it: a key may be a subentity's,
   at any step, and is passed over for objects of other entities. */
-(void)_prefetchKeys:(NSArray *)keys ofObject:(NSManagedObject *)object {
   NSString *key=[keys objectAtIndex:0];

   if([[[object entity] relationshipsByName] objectForKey:key]==nil)
    return;

   id value=[object valueForKey:key];

   if([keys count]==1 || value==nil)
    return;

   NSArray *rest=[keys subarrayWithRange:NSMakeRange(1,[keys count]-1)];

   if([value isKindOfClass:[NSManagedObject class]])
    [self _prefetchKeys:rest ofObject:value];
   else
    for(NSManagedObject *member in value)
     [self _prefetchKeys:rest ofObject:member];
}

-(void)_prefetchRowsForObjects:(NSArray *)objects fromStore:(NSPersistentStore *)store {
   if(![store respondsToSelector:@selector(_rowsForObjectIDs:)] || ![store respondsToSelector:@selector(_writeGeneration)])
    return;

   /* Every fetched object's row, as Apple's fetch reads them: a fault
      holds its row for its first read, and the coordinator's row cache
      takes each - an object already realized keeps its values, but a
      context filling a fault for it later reads the row as fetched. */
   NSMutableArray *read=[NSMutableArray array];

   for(NSManagedObject *object in objects)
    if([[object objectID] persistentStore]==store && ![[object objectID] isTemporaryID])
     [read addObject:[object objectID]];

   if([read count]==0)
    return;

   id<CDRowPrefetchingStore> reader=(id<CDRowPrefetchingStore>)store;
   unsigned long long        generation=[reader _writeGeneration];
   NSDictionary             *rows=[reader _rowsForObjectIDs:read];
   CDRowCache               *rowCache=[_storeCoordinator _rowCache];

   for(NSManagedObject *object in objects){
    NSIncrementalStoreNode *row=[rows objectForKey:[object objectID]];

    if(row==nil)
     continue;
    [rowCache setRow:row forObjectID:[object objectID]];
    if([object isFault])
     [object _holdPrefetchedRow:row generation:generation];
   }
}

/* Store access from every context funnels through the coordinator's
   recursive lock, serializing queue-confined contexts running on
   different threads (Apple's coordinator serializes internally the
   same way).  The wrappers bracket the whole operation; the lock is
   recursive so nested store round trips (fault fires, internal
   re-fetches) are free. */
-(NSArray *)executeFetchRequest:(NSFetchRequest *)fetchRequest error:(NSError **)error {
   NSArray *result=nil;
   NSPersistentStoreCoordinator *lockedCoordinator=
       (_parentContext==nil)?[self persistentStoreCoordinator]:nil;

   /* As Apple's: a fetch (or count) that sees pending changes processes
      them first when one of them is a deletion, so it sees the
      deletion's rules applied - a deleted object out of its owner's
      to-many, cascades deleted.  Inserts and updates alone stay pending,
      told of as the event ends.  Dictionary rows, which reflect the
      stores only, leave them pending. */
   if([fetchRequest includesPendingChanges] && [fetchRequest resultType]!=NSDictionaryResultType &&
      _processingPendingChanges==0 && _deletedSinceProcessing)
    [self processPendingChanges];

   [lockedCoordinator lock];
   NS_DURING
    result=[self _coordinatorLocked_executeFetchRequest:fetchRequest error:error];
   NS_HANDLER
    [lockedCoordinator unlock];
    [localException raise];
   NS_ENDHANDLER
   [lockedCoordinator unlock];
   return result;
}

/* An asynchronous fetch is its own "user event" on the context's
   queue: executeRequest: returns the result handle immediately, the
   wrapped fetch runs through the ordinary fetch path (so entity-name
   resolution, parent-chain forwarding and coordinator locking all
   apply), and the completion block is called on the queue with the
   populated result.  Cancellation (result -cancel, or cancelling a
   parent NSProgress) is checked before the fetch runs; a cancelled
   request delivers an EMPTY finalResult with no operationError -
   arbitrated on macOS, where an earlier version of this path reported
   NSUserCancelledError and Apple instead delivered the completion
   with an empty array and a nil error. */
-(NSAsynchronousFetchResult *)_executeAsynchronousFetchRequest:(NSAsynchronousFetchRequest *)request error:(NSError **)error {
   [self _raiseIfConfinement:@selector(executeRequest:error:)];

   NSFetchRequest *fetch=[[request fetchRequest] copy];   /* execution is deferred; snapshot the fetch */
   NSInteger estimate=[request estimatedResultCount];
   NSProgress *progress=[NSProgress progressWithTotalUnitCount:(estimate>0)?estimate:1];
   NSAsynchronousFetchResult *result=[[[NSAsynchronousFetchResult alloc]
       _initWithManagedObjectContext:self
                        fetchRequest:request
                            progress:progress] autorelease];
   NSPersistentStoreAsynchronousFetchResultCompletionBlock completion=[request completionBlock];

   [self performBlock:^{
     if([progress isCancelled])
      [result _setFinalResult:[NSArray array]];
     else {
      NSError *fetchError=nil;
      NSArray *rows=[self executeFetchRequest:fetch error:&fetchError];

      if(rows!=nil)
       [result _setFinalResult:rows];
      else
       [result _setOperationError:fetchError];
     }
     [progress setCompletedUnitCount:[progress totalUnitCount]];
     if(completion!=NULL)
      completion(result);
    }];
   [fetch release];
   return result;
}

/* Batch requests go straight to a store through the coordinator (its
   lock serializes them against ordinary fetch/save traffic); contexts
   are bypassed entirely, so registered objects stay stale until
   refreshed or told via mergeChangesFromRemoteContextSave:. */
-(NSPersistentStoreResult *)_executeBatchRequest:(NSPersistentStoreRequest *)request error:(NSError **)error {
   NSPersistentStoreCoordinator *coordinator=[self persistentStoreCoordinator];

   /* A delete request built around an entity-name-only fetch request
      resolves the name here, like executeFetchRequest: does. */
   if([request isKindOfClass:[NSBatchDeleteRequest class]]){
    NSFetchRequest *fetch=[(NSBatchDeleteRequest *)request fetchRequest];

    if(fetch!=nil && [fetch _entityIfResolved]==nil && [fetch entityName]!=nil){
     NSEntityDescription *named=[[[coordinator managedObjectModel] entitiesByName] objectForKey:[fetch entityName]];

     if(named==nil)
      [NSException raise:NSInvalidArgumentException
                  format:@"executeRequest:error: could not locate an entity named '%@' in this model.",[fetch entityName]];

     [fetch setEntity:named];
    }
   }

   NSArray *stores=[request affectedStores];

   if([stores count]==0)
    stores=[coordinator persistentStores];

   NSPersistentStore *store=([stores count]>0)?[stores objectAtIndex:0]:nil;

   if(![store isKindOfClass:[NSIncrementalStore class]]){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain
                                code:NSPersistentStoreUnsupportedRequestTypeError
                            userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"%@ does not support batch requests.",[store class]] forKey:NSLocalizedDescriptionKey]];
    return nil;
   }

   id result=nil;

   [coordinator lock];
   NS_DURING
    result=[(NSIncrementalStore *)store executeRequest:request withContext:self error:error];
   NS_HANDLER
    [coordinator unlock];
    [localException raise];
   NS_ENDHANDLER
   [coordinator unlock];
   return result;
}

-(NSPersistentStoreResult *)executeRequest:(NSPersistentStoreRequest *)request error:(NSError **)error {
   if([request isKindOfClass:[NSAsynchronousFetchRequest class]])
    return [self _executeAsynchronousFetchRequest:(NSAsynchronousFetchRequest *)request error:error];

   NSPersistentStoreRequestType type=[request requestType];

   if(type==NSBatchInsertRequestType || type==NSBatchUpdateRequestType || type==NSBatchDeleteRequestType)
    return [self _executeBatchRequest:request error:error];

   /* History requests take the same store-direct, coordinator-locked
      path as batch requests (the batch-delete entity resolution inside
      it is class-guarded and does not apply). */
   if(type==NSPersistentHistoryRequestType)
    return [self _executeBatchRequest:request error:error];

   [NSException raise:NSInvalidArgumentException
               format:@"executeRequest:error: does not support requests of class %@.",[request class]];
   return nil;
}

-(NSArray *)_coordinatorLocked_executeFetchRequest:(NSFetchRequest *)fetchRequest error:(NSError **)error {
   /* A request created with an entity name resolves it against the
      coordinator's model at execution time, matching Apple.  (The
      private accessor avoids the NSObjectInaccessibleException that
      -entity raises on an unresolved name-based request.) */
   if([fetchRequest _entityIfResolved]==nil && [fetchRequest entityName]!=nil){
    NSEntityDescription *named=[[[[self persistentStoreCoordinator] managedObjectModel] entitiesByName] objectForKey:[fetchRequest entityName]];

    if(named==nil){
     [NSException raise:NSInvalidArgumentException
                 format:@"executeFetchRequest:error: could not locate an entity named '%@' in this model.",[fetchRequest entityName]];
    }

    [fetchRequest setEntity:named];
   }

   if(_parentContext!=nil)
    return [self _executeFetchRequestThroughParent:fetchRequest error:error];

   NSArray *affectedStores=[fetchRequest affectedStores];

   if(affectedStores==nil)
    affectedStores=[[self persistentStoreCoordinator] persistentStores];

   NSFetchRequestResultType resultType=[fetchRequest resultType];
   NSPredicate             *predicate=[fetchRequest predicate];

   /* Apple's fetch is two layers: the store answers with the last saved
      state, then the context overlays this context's unsaved inserts,
      updates and deletes and emits the result in the shape resultType
      asked for.  The overlay is skipped when includesPendingChanges is
      NO, when there is nothing pending - and always for dictionary
      results, which Apple documents as reflecting the persistent store
      only ("A value of YES is not supported in conjunction with the
      result type NSDictionaryResultType"). */
   BOOL mergePending=[fetchRequest includesPendingChanges] &&
                     resultType!=NSDictionaryResultType &&
                     ([_insertedObjects count]>0 || [_updatedObjects count]>0 || [_deletedObjects count]>0);

   if(!mergePending){
    /* Pass-through: the store's answer, already in the requested shape
       when a single incremental store can produce it.  Dictionary
       requests that need grouping, having, expression or relationship
       columns are shaped here instead - stores only shape plain
       attribute rows. */
    /* A store may say it can shape a grouped or aggregated request
       itself - a SQL store answers one in a single statement, where
       shaping here means fetching every object first.  It is asked by
       respondsToSelector:, so no store has to know about this. */
    BOOL storeShapes=NO;

    if([affectedStores count]==1 && resultType==NSDictionaryResultType){
     NSPersistentStore *store=[affectedStores objectAtIndex:0];

     storeShapes=[store respondsToSelector:@selector(_canShapeDictionaryRequest:)] &&
                 [(id)store _canShapeDictionaryRequest:fetchRequest];
    }

    if([affectedStores count]==1 &&
       [[affectedStores objectAtIndex:0] isKindOfClass:[NSIncrementalStore class]] &&
       !(resultType==NSDictionaryResultType &&
         [self _dictionaryRequestNeedsContextShaping:fetchRequest] &&
         !storeShapes)){
     NSIncrementalStore *store=[affectedStores objectAtIndex:0];
     BOOL                readsRows=[store respondsToSelector:@selector(_rowsForObjectIDs:)] &&
                                   [store respondsToSelector:@selector(_writeGeneration)];

     /* With a batch size, only the IDs now: an object is registered, and
        the rows of its batch read, when it or another of its batch is
        first asked for, as on Apple. */
     if(resultType==NSManagedObjectResultType && [fetchRequest fetchBatchSize]>0 && readsRows){
      NSFetchRequest *identities=[[fetchRequest copy] autorelease];
      NSArray        *objectIDs;

      [identities setResultType:NSManagedObjectIDResultType];
      objectIDs=[store executeRequest:identities withContext:self error:error];
      if(objectIDs==nil)
       return nil;
      return [[[CDBatchFaultingArray alloc] initWithObjectIDs:objectIDs store:store context:self request:fetchRequest] autorelease];
     }

     NSArray *passed=[store executeRequest:fetchRequest withContext:self error:error];

     /* The rows of the faults found, read now in a few queries rather
        than one query each as they are first read. */
     if(passed!=nil && resultType==NSManagedObjectResultType && [fetchRequest includesPropertyValues])
      [self _prefetchRowsForObjects:passed fromStore:store];

     /* Realization options are enforced here too - a store is free to
        return faults regardless of them (realizing an already-realized
        object, or re-walking a prefetched key path, is a no-op). */
     if(passed!=nil)
      [self _finalizeFetchedObjects:passed request:fetchRequest];
     return passed;
    }

    /* Atomic stores (and multi-store unions): collect the saved
       membership, then shape it here.  Membership and dictionary values
       come from the stores' saved snapshots (cache nodes / committed
       values); note that returned managed objects still show this
       context's in-memory values - membership and values are separate
       questions, as on Apple. */
    NSMutableArray *objects=[NSMutableArray array];
    NSMutableArray *savedSnapshots=[NSMutableArray array]; /* parallel to objects */

    /* Shaping collapses rows - a group is one row, an aggregate over no
       grouping is one row - so the order cannot be taken until the rows
       exist: "headcount" is a name on a row, not a key on any object.
       The ordering therefore happens after shaping, and the stores are
       not asked for one they would have to raise on. */
    BOOL reshapes=(resultType==NSDictionaryResultType && [self _dictionaryRequestReshapesRows:fetchRequest]);
    NSSet *aggregatedRelationships=(resultType==NSDictionaryResultType)
        ?[self _relationshipsReachedByKeyPaths:fetchRequest]
        :[NSSet set];

    for(NSPersistentStore *genericStore in affectedStores){
     if([genericStore isKindOfClass:[NSIncrementalStore class]]){
      NSFetchRequest *inner=[[fetchRequest copy] autorelease];

      [inner setResultType:NSManagedObjectResultType];
      /* Limits apply to the union, not to each store; a store answers
         with saved state by definition, so the pending-changes flag is
         cleared on the request it sees. */
      [inner setFetchLimit:0];
      [inner setFetchOffset:0];
      [inner setIncludesPendingChanges:NO];

      if(reshapes)
       [inner setSortDescriptors:nil];

      NSArray *fetched=[(NSIncrementalStore *)genericStore executeRequest:inner withContext:self error:error];

      if(fetched==nil)
       return nil;

      for(NSManagedObject *check in fetched){
       [objects addObject:check];
       /* Raw row snapshot - unfired to-many faults stay unfired, except
          for the relationships an aggregate has to read. */
       [savedSnapshots addObject:[self _snapshotOf:check relationships:aggregatedRelationships]];
      }
      continue;
     }

     if(![genericStore isKindOfClass:[NSAtomicStore class]])
      continue;

     NSPredicate *nodePredicate=CDPredicateReplacingObjectIDs(predicate,CDCacheNodeForObjectID,genericStore);

     for(NSAtomicStoreCacheNode *node in [(NSAtomicStore *)genericStore cacheNodes]){
      NSEntityDescription *nodeEntity=[[node objectID] entity];

      if(![nodeEntity _isKindOfEntity:[fetchRequest entity]])
       continue;
      if(![fetchRequest includesSubentities] &&
         ![[nodeEntity name] isEqualToString:[[fetchRequest entity] name]])
       continue;

      /* Saved membership: the predicate is evaluated against the cache
         node (KVC over the node's property cache). */
      if(nodePredicate!=nil && ![nodePredicate evaluateWithObject:node])
       continue;

      NSManagedObject *cached=[self objectWithID:[node objectID]];

      [objects addObject:cached];
      [savedSnapshots addObject:([aggregatedRelationships count]>0)
          ?[self _snapshotOf:cached relationships:aggregatedRelationships]
          :(NSDictionary *)[node propertyCache]];
     }
    }

    /* Order, then window, then shape - except when shaping collapses
       rows, where the order comes after instead.  That is SQL's order
       too (GROUP BY, HAVING, ORDER BY, LIMIT). */
    if(!reshapes && [[fetchRequest sortDescriptors] count]>0){
     NSArray *sorted=[objects sortedArrayUsingDescriptors:[fetchRequest sortDescriptors]];
     NSMutableArray *reorderedSnapshots=[NSMutableArray array];

     for(NSManagedObject *object in sorted)
      [reorderedSnapshots addObject:[savedSnapshots objectAtIndex:[objects indexOfObjectIdenticalTo:object]]];

     objects=[NSMutableArray arrayWithArray:sorted];
     savedSnapshots=reorderedSnapshots;
    }

    NSUInteger offset=[fetchRequest fetchOffset],limit=[fetchRequest fetchLimit];

    /* Dictionary rows window after shaping - grouping, DISTINCT and
       LIMIT compose in that order, as in SQL. */
    if(resultType==NSDictionaryResultType){
     NSMutableArray *rows=[NSMutableArray arrayWithArray:
      [self _dictionaryResultsForRequest:fetchRequest snapshots:savedSnapshots]];

     /* The rows can be ordered now that they have their names.  A
        descriptor keyed on something the rows do not carry is left
        alone rather than raising on a dictionary that has no such
        key. */
     if(reshapes && [[fetchRequest sortDescriptors] count]>0 && [rows count]>0){
      NSDictionary *first=[rows objectAtIndex:0];
      NSMutableSet *names=[NSMutableSet set];
      BOOL          sortable=YES;

      /* A column a row leaves out is nil there, which sorts as nil. */
      for(id property in [fetchRequest propertiesToFetch])
       [names addObject:[property isKindOfClass:[NSString class]]?property:[(NSPropertyDescription *)property name]];
      for(NSSortDescriptor *descriptor in [fetchRequest sortDescriptors])
       if([first objectForKey:[descriptor key]]==nil && ![names containsObject:[descriptor key]])
        sortable=NO;

      if(sortable)
       rows=[NSMutableArray arrayWithArray:[rows sortedArrayUsingDescriptors:[fetchRequest sortDescriptors]]];
     }

     if(offset>0){
      if(offset>=[rows count])
       [rows removeAllObjects];
      else
       [rows removeObjectsInRange:NSMakeRange(0,offset)];
     }
     if(limit>0 && [rows count]>limit)
      [rows removeObjectsInRange:NSMakeRange(limit,[rows count]-limit)];
     return rows;
    }

    if(offset>0){
     if(offset>=[objects count])
      [objects removeAllObjects];
     else
      [objects removeObjectsInRange:NSMakeRange(0,offset)];
    }
    if(limit>0 && [objects count]>limit)
     [objects removeObjectsInRange:NSMakeRange(limit,[objects count]-limit)];

    switch(resultType){

     case NSManagedObjectIDResultType: {
      NSMutableArray *ids=[NSMutableArray array];

      for(NSManagedObject *object in objects)
       [ids addObject:[object objectID]];
      return ids;
     }

     case NSCountResultType:
      return [NSArray arrayWithObject:[NSNumber numberWithUnsignedInteger:[objects count]]];

     default:
      [self _finalizeFetchedObjects:objects request:fetchRequest];
      return objects;
    }
   }

   /* Overlay path: membership is recomputed with this context's
      in-memory state.  Saved candidates come from the stores with the
      predicate applied but without limit/offset (the window only makes
      sense after the merge); deletes are dropped, updated objects are
      re-tested with their current values (in both directions), unsaved
      inserts are added when they match. */
   NSMutableArray *merged=[NSMutableArray array];
   NSMutableSet   *seen=[NSMutableSet set];

   for(NSPersistentStore *genericStore in affectedStores){
    if([genericStore isKindOfClass:[NSIncrementalStore class]]){
     NSFetchRequest *inner=[[fetchRequest copy] autorelease];

     [inner setResultType:NSManagedObjectResultType];
     [inner setFetchLimit:0];
     [inner setFetchOffset:0];
     [inner setIncludesPendingChanges:NO];

     NSArray *fetched=[(NSIncrementalStore *)genericStore executeRequest:inner withContext:self error:error];

     if(fetched==nil)
      return nil;

     /* The rows read, as with nothing pending: a refresh after this
        fetch takes them, as on Apple. */
     if(resultType==NSManagedObjectResultType && [fetchRequest includesPropertyValues])
      [self _prefetchRowsForObjects:fetched fromStore:genericStore];

     for(NSManagedObject *check in fetched){
      if(![seen containsObject:check]){
       [seen addObject:check];
       [merged addObject:check];
      }
     }
     continue;
    }

    if(![genericStore isKindOfClass:[NSAtomicStore class]])
     continue;

    NSPredicate *nodePredicate=CDPredicateReplacingObjectIDs(predicate,CDCacheNodeForObjectID,genericStore);

    for(NSAtomicStoreCacheNode *node in [(NSAtomicStore *)genericStore cacheNodes]){
     NSEntityDescription *nodeEntity=[[node objectID] entity];

     if(![nodeEntity _isKindOfEntity:[fetchRequest entity]])
      continue;
     if(![fetchRequest includesSubentities] &&
        ![[nodeEntity name] isEqualToString:[[fetchRequest entity] name]])
      continue;
     if(nodePredicate!=nil && ![nodePredicate evaluateWithObject:node])
      continue;

     NSManagedObject *check=[self objectWithID:[node objectID]];

     if(![seen containsObject:check]){
      [seen addObject:check];
      [merged addObject:check];
     }
    }
   }

   /* Drop pending deletes; re-test pending updates with in-memory
      values. */
   NSMutableArray *overlaid=[NSMutableArray array];

   for(NSManagedObject *check in merged){
    if([_deletedObjects containsObject:check])
     continue;
    if(predicate!=nil && [_updatedObjects containsObject:check] &&
       ![predicate evaluateWithObject:check])
     continue;
    [overlaid addObject:check];
   }

   /* Pending updates that only match with their unsaved values, and
      pending inserts. */
   NSMutableSet *additions=[NSMutableSet setWithSet:_updatedObjects];

   [additions unionSet:_insertedObjects];

   for(NSManagedObject *check in additions){
    if([_deletedObjects containsObject:check])
     continue;
    if([seen containsObject:check] && ![overlaid containsObject:check])
     continue; /* store candidate that the overlay already rejected */
    if([overlaid containsObject:check])
     continue;
    if(![[check entity] _isKindOfEntity:[fetchRequest entity]])
     continue;
    if(![fetchRequest includesSubentities] &&
       ![[[check entity] name] isEqualToString:[[fetchRequest entity] name]])
     continue;
    if(![affectedStores containsObject:[[check objectID] persistentStore]])
     continue;
    /* Membership of pending objects is decided with their in-memory
       values; a relationship key path in the predicate can fire faults
       here, as it does on Apple ("changes are evaluated in memory"). */
    if(predicate!=nil && ![predicate evaluateWithObject:check])
     continue;
    [overlaid addObject:check];
   }

   if([[fetchRequest sortDescriptors] count]>0)
    [overlaid sortUsingDescriptors:[fetchRequest sortDescriptors]];

   NSUInteger offset=[fetchRequest fetchOffset],limit=[fetchRequest fetchLimit];

   if(offset>0){
    if(offset>=[overlaid count])
     [overlaid removeAllObjects];
    else
     [overlaid removeObjectsInRange:NSMakeRange(0,offset)];
   }
   if(limit>0 && [overlaid count]>limit)
    [overlaid removeObjectsInRange:NSMakeRange(limit,[overlaid count]-limit)];

   switch(resultType){

    case NSManagedObjectIDResultType: {
     /* Sorted like the object fetch.  (Apple does not reliably sort
        the overlay-only portion of an ID fetch - the port's fully
        sorted answer is a deliberate divergence inside behavior Apple
        leaves unspecified; do not rely on Apple-identical ID order.) */
     NSMutableArray *ids=[NSMutableArray array];

     for(NSManagedObject *object in overlaid)
      [ids addObject:[object objectID]];
     return ids;
    }

    case NSCountResultType:
     return [NSArray arrayWithObject:[NSNumber numberWithUnsignedInteger:[overlaid count]]];

    default:
     [self _finalizeFetchedObjects:overlaid request:fetchRequest];
     return overlaid;
   }
}

-(NSUInteger)countForFetchRequest:(NSFetchRequest *)request error:(NSError **)error {
   /* Matching Apple: the number of objects the request would have
      returned from executeFetchRequest:, or NSNotFound on error. */
   NSFetchRequest *counted=[[request copy] autorelease];

   [counted setResultType:NSCountResultType];

   NSArray *result=[self executeFetchRequest:counted error:error];

   if(result==nil)
    return NSNotFound;

   return [[result lastObject] unsignedIntegerValue];
}

-(NSManagedObject *)existingObjectWithID:(NSManagedObjectID *)objectID error:(NSError **)error {
   NSManagedObject *result=nil;
   NSPersistentStoreCoordinator *lockedCoordinator=
       (_parentContext==nil)?[self persistentStoreCoordinator]:nil;

   [lockedCoordinator lock];
   NS_DURING
    result=[self _coordinatorLocked_existingObjectWithID:objectID error:error];
   NS_HANDLER
    [lockedCoordinator unlock];
    [localException raise];
   NS_ENDHANDLER
   [lockedCoordinator unlock];
   return result;
}

-(NSManagedObject *)_coordinatorLocked_existingObjectWithID:(NSManagedObjectID *)objectID error:(NSError **)error {
   /* Matching Apple: an object the context recognizes is returned
      directly; otherwise a fully realized object is fetched from the
      persistent store - this method never returns a fault.  When the
      object exists in neither, it fails. */
   NSManagedObject *registered=(objectID!=nil)?[self objectRegisteredForID:objectID]:nil;

   if(registered!=nil && ![registered isFault])
    return registered;

   BOOL exists=NO;

   /* A child context asks its parent - the parent's current state is
      the child's backing "store". */
   if(_parentContext!=nil){
    if(objectID!=nil){
     NSManagedObjectContext *parent=_parentContext;
     __block BOOL parentHasIt=NO;
     __block NSError *parentError=nil;

     [parent _performAsChainMemberAndWait:^{
       NSError *innerError=nil;
       parentHasIt=([parent existingObjectWithID:objectID error:&innerError]!=nil);
       parentError=[innerError retain];
      }];
     [parentError autorelease];
     exists=parentHasIt;
     if(!exists && parentError!=nil && error!=NULL){
      *error=parentError;
      return nil;
     }
    }
    if(!exists){
     if(error!=NULL){
      NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];

      [userInfo setObject:[NSString stringWithFormat:@"The object with ID %@ could not be found in the parent context.",objectID] forKey:NSLocalizedDescriptionKey];
      *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSManagedObjectReferentialIntegrityError userInfo:userInfo];
     }
     return nil;
    }

    NSManagedObject *object=[self objectWithID:objectID];

    [object _committedValues];   /* realized through the parent */
    return object;
   }

   if(objectID!=nil && ![objectID isTemporaryID]){
    NSPersistentStore *store=[objectID persistentStore];

    if([store isKindOfClass:[NSIncrementalStore class]]){
     NSError                *nodeError=nil;
     NSIncrementalStoreNode *node=[(NSIncrementalStore *)store newValuesForObjectWithID:objectID withContext:self error:&nodeError];

     exists=(node!=nil);
     [node release];
    }
    else if([store isKindOfClass:[NSAtomicStore class]])
     exists=([(NSAtomicStore *)store cacheNodeForObjectID:objectID]!=nil);
   }

   if(!exists){
    if(error!=NULL){
     NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];

     [userInfo setObject:[NSString stringWithFormat:@"The object with ID %@ could not be found in the persistent store.",objectID] forKey:NSLocalizedDescriptionKey];

     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSManagedObjectReferentialIntegrityError userInfo:userInfo];
    }
    return nil;
   }

   NSManagedObject *object=[self objectWithID:objectID];

   /* Realize the object's values so a fault is never returned. */
   [object _committedValues];

   return object;
}

-(void)insertObject:(NSManagedObject *)object {
   /* chain-aware: a child stamps the ROOT's store on the (shared) ID,
      so the object is fetchable at every level and saveable at the
      root without reassignment */
   NSPersistentStore *store=[[self persistentStoreCoordinator] _persistentStoreForObject:object];
   
   [[object objectID] setStoreIdentifier:[store identifier]];
   [[object objectID] setPersistentStore:store];

   [object _setManagedObjectContext:self];

   [_insertedObjects addObject:object];
   [_updatedObjects addObject:object];
   [self _registerObject:object];

   [self _noteObjectInsertedForUndo:object];

   [_pendingInsertedObjects addObject:object];
   [_pendingDeletedObjects removeObject:object];
   [self _requestProcessPendingChanges];
}

-(void)deleteObject:(NSManagedObject *)object {
   /* Apple re-invokes the callback each time deleteObject: is called,
      even when the object is already marked for deletion. */
   [object prepareForDeletion];

   if(![_deletedObjects containsObject:object])
    [self _noteObjectDeletedForUndo:object];

   [_deletedObjects addObject:object];
   [_deletionsToPropagate addObject:object];
   _deletedSinceProcessing=YES;

   /* An object that was inserted and deleted in the same event is not
      reported at all, matching Apple's behavior. */
   if([_pendingInsertedObjects containsObject:object])
    [_pendingInsertedObjects removeObject:object];
   else
    [_pendingDeletedObjects addObject:object];

   [_pendingUpdatedObjects removeObject:object];
   [_pendingRefreshedObjects removeObject:object];
   [self _requestProcessPendingChanges];
}

-(void)assignObject:object toPersistentStore:(NSPersistentStore *)store {
   [object retain];

   [self _unmapID:[object objectID]];

   [[object objectID] setStoreIdentifier:[store identifier]];

   [[object objectID] setPersistentStore:store];

   [self _mapObject:object forID:[object objectID]];
   [object release];
}

-(void)detectConflictsForObject:(NSManagedObject *)object {
    NSUnimplementedMethod();
}

-(void)refreshObject:(NSManagedObject *)object mergeChanges:(BOOL)flag {
   if(flag){
    /* Reload persisted values from the store while keeping in-memory
       changes. */
    [object _invalidateCommittedValues];
   }
   else {
    /* Turn the object back into a fault, discarding in-memory changes. */
    [object willTurnIntoFault];
    [object _discardChangedValues];
    [object _invalidateCommittedValues];
    [object _setFault:YES];
    [_updatedObjects removeObject:object];
    [object didTurnIntoFault];
   }

   if(![_pendingDeletedObjects containsObject:object] && ![_pendingInsertedObjects containsObject:object]){
    [_pendingRefreshedObjects addObject:object];
    /* Changes kept are still changes: Apple reports such an object both
       updated and refreshed. */
    if(!flag)
     [_pendingUpdatedObjects removeObject:object];
    [self _requestProcessPendingChanges];
   }
}

-(void)_requestProcessPendingChanges {
    /* Private-queue contexts have no run loop: pending changes are
       processed when the current performBlock: "user event" ends (or
       at the next explicit processPendingChanges / save).  Scheduling
       on the MAIN run loop from a worker thread would both race and
       process on the wrong thread.  So would a thread-confined context
       made on a worker thread (NSMigrationManager's, on the thread a
       migration runs on), whichever thread asks: its changes wait for
       whatever processes them next on its own thread - an explicit
       processPendingChanges, a save, an undo or redo.
       Apple's waits so too, even on a worker spinning its own run loop
       (checked on macOS). */
    if(_concurrencyType==NSPrivateQueueConcurrencyType)
     return;
    if(_concurrencyType==NSConfinementConcurrencyType && !_confinedToMainThread)
     return;

    if(!_requestedProcessPendingChanges){

	NSRunLoop *runLoop = [NSRunLoop mainRunLoop];
	/* Concrete mode names rather than NSRunLoopCommonModes: GNUstep's
	   run loop performers match mode strings literally (the constant
	   exists but nothing expands it), so a performer filed under the
	   "common modes" pseudo-mode never fires and pending-change
	   processing (change notifications, undo registration) is deferred
	   until the next explicit -processPendingChanges, typically the
	   save.  The AppKit modes are spelled as literals to keep CoreData
	   off AppKit.  (Reported by UDQuakeTools.) */
	[runLoop performSelector: @selector(_processPendingChangesForRequest)
		 target: self
		 argument: nil
		 order: 0
		 modes: [NSArray arrayWithObjects:
		            NSDefaultRunLoopMode,
		            @"NSModalPanelRunLoopMode",
		            @"NSEventTrackingRunLoopMode",
		            nil]];
	_requestedProcessPendingChanges = YES;
   }
}

-(void)_releaseObjectsInsertedAndDeleted {
   NSMutableArray *leaving=nil;

   for(NSManagedObject *object in _deletedObjects){
    if([_insertedObjects containsObject:object]){
     if(leaving==nil)
      leaving=[NSMutableArray array];
     [leaving addObject:object];
    }
   }

   for(NSManagedObject *object in leaving){
    [[object retain] autorelease];   /* the sets below may hold the last reference */

    [_registeredObjects removeObject:object];
    [_retainedObjects removeObject:object];
    [self _unmapID:[object objectID]];

    [_insertedObjects removeObject:object];
    [_updatedObjects removeObject:object];
    [_deletedObjects removeObject:object];

    [object _setManagedObjectContext:nil];
   }
}

/* Apple's delete propagation, at the end of the event that deleted: a
   cascade relationship's objects deleted too, and a nullify
   relationship's emptied, which takes the deleted object out of the
   inverse (a to-many no longer holds it, a to-one no longer names it).
   Deny and no-action relationships are left as they are, for the save to
   refuse or keep.  The changes are the event's, and undone with it. */
-(void)_propagateDeletes {
   [_deletionsToPropagate intersectSet:_deletedObjects];   /* undone since */
   if([_deletionsToPropagate count]==0)
    return;

   NSArray *deletions=[_deletionsToPropagate allObjects];

   [_deletionsToPropagate removeAllObjects];
   [self _propagateCascadeDeletesOf:deletions];

   /* The cascade's deletions are this event's too. */
   [_deletionsToPropagate intersectSet:_deletedObjects];
   deletions=[deletions arrayByAddingObjectsFromArray:[_deletionsToPropagate allObjects]];
   [_deletionsToPropagate removeAllObjects];

   [self _nullifyRelationshipsOf:deletions onlyByRule:YES];

   /* A deleted object is not an updated one, as on Apple: only the
      objects it was taken out of are. */
   for(NSManagedObject *deleted in _deletedObjects){
    [_updatedObjects removeObject:deleted];
    [_pendingUpdatedObjects removeObject:deleted];
   }
}

-(void)_processPendingChanges {
    NSDictionary *userInfo=nil;

    /* Before anything is reported or registered for undo: the
       propagation's own changes are this event's.  While the request
       flag is still up, so that they do not ask for another event.  The
       depth comes down however this ends, so that a raise from inside
       does not leave every later fetch skipping pending changes. */
    _processingPendingChanges++;
    @try {
     if(_propagatesDeletesAtEndOfEvent)
      [self _propagateDeletes];
     userInfo=[self _takePendingChanges];
    }
    @finally {
     _processingPendingChanges--;
    }

    if(userInfo!=nil)
     [[NSNotificationCenter defaultCenter] postNotificationName:NSManagedObjectContextObjectsDidChangeNotification object:self userInfo:userInfo];
}

/* The event's changes, registered for undo and taken out of the pending
   sets as the notification's userInfo - nil when there is nothing to
   tell. */
-(NSDictionary *)_takePendingChanges {
    _requestedProcessPendingChanges = NO;
    _deletedSinceProcessing = NO;

    /* Undo registration happens at event granularity, before the early
       return: an insert-then-delete of the same object nets out of the
       pending sets but must still be captured (its undo resurrects and
       re-removes, arriving back at nothing). */
    [self _registerUndoEventIfNeeded];

    /* An object inserted and deleted with no save in between never
       reached a store, so nothing is left for the context to hold: Apple
       takes it out altogether - no context, in none of the context's
       sets, and refused as the destination of a relationship thereafter.
       Before the early return, because the pair cancels out of the
       pending sets and may leave nothing to notify about. */
    [self _releaseObjectsInsertedAndDeleted];

    if([_pendingInsertedObjects count]==0 && [_pendingUpdatedObjects count]==0 &&
       [_pendingDeletedObjects count]==0 && [_pendingRefreshedObjects count]==0)
     return nil;

    NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];

    if([_pendingInsertedObjects count]>0)
     [userInfo setObject:[[_pendingInsertedObjects copy] autorelease] forKey:NSInsertedObjectsKey];
    if([_pendingUpdatedObjects count]>0)
     [userInfo setObject:[[_pendingUpdatedObjects copy] autorelease] forKey:NSUpdatedObjectsKey];
    if([_pendingDeletedObjects count]>0)
     [userInfo setObject:[[_pendingDeletedObjects copy] autorelease] forKey:NSDeletedObjectsKey];
    if([_pendingRefreshedObjects count]>0)
     [userInfo setObject:[[_pendingRefreshedObjects copy] autorelease] forKey:NSRefreshedObjectsKey];

    [_pendingInsertedObjects removeAllObjects];
    [_pendingUpdatedObjects removeAllObjects];
    [_pendingDeletedObjects removeAllObjects];
    [_pendingRefreshedObjects removeAllObjects];

    return userInfo;
}

-(void)processPendingChanges {
   if(_requestedProcessPendingChanges){
    [[NSRunLoop mainRunLoop] cancelPerformSelector: @selector(_processPendingChangesForRequest)
                             target: self
                             argument: nil];
   }
   
   [self _processPendingChanges];
}


-(void)_processPendingChangesForRequest {
    [self _processPendingChanges];
}

/* --- undo support -------------------------------------------------- */

/* Values held for the undo manager: primitive relationship collections
   are mutated in place by inverse maintenance, so they are copied on
   capture and again on restore; attribute values are retained as-is.
   nil is boxed as NSNull. */
static id CDUndoCapturedValue(id value){
   if(value==nil)
    return [NSNull null];
   if([value isKindOfClass:[NSSet class]] || [value isKindOfClass:[NSArray class]])
    return [[value mutableCopy] autorelease];
   return value;
}

static id CDUndoRestoredValue(id value){
   if(value==(id)[NSNull null])
    return nil;
   if([value isKindOfClass:[NSSet class]] || [value isKindOfClass:[NSArray class]])
    return [[value mutableCopy] autorelease];
   return value;
}

-(void)_clearUndoEventCapture {
   NSResetMapTable(_undoEventOldValues);
   [_undoEventInserted removeAllObjects];
   [_undoEventDeleted removeAllObjects];
}

-(void)_disableUndoRegistration {
   _undoRegistrationDisabled++;
}

-(void)_enableUndoRegistration {
   _undoRegistrationDisabled--;
}

/* Called by NSManagedObject BEFORE a modeled property changes.  The
   first change to each (object, key) in an event wins: the recorded
   value is the property's value at the event boundary, which is what
   undoing the event must restore. */
-(void)_object:(NSManagedObject *)object willChangeValueForKey:(NSString *)key {
   if(_undoManager==nil || _undoRegistrationDisabled>0)
    return;
   if(NSMapGet(_objectIdToObject,[object objectID])!=object)
    return;
   if([[[object entity] propertiesByName] objectForKey:key]==nil)
    return;

   NSMutableDictionary *byKey=NSMapGet(_undoEventOldValues,object);

   if(byKey==nil){
    byKey=[NSMutableDictionary dictionary];
    NSMapInsert(_undoEventOldValues,object,byKey);
   }
   if([byKey objectForKey:key]==nil)
    [byKey setObject:CDUndoCapturedValue([object primitiveValueForKey:key]) forKey:key];
}

-(void)_noteObjectInsertedForUndo:(NSManagedObject *)object {
   if(_undoManager==nil || _undoRegistrationDisabled>0)
    return;
   if(![_undoEventInserted containsObject:object])
    [_undoEventInserted addObject:object];
}

-(void)_noteObjectDeletedForUndo:(NSManagedObject *)object {
   if(_undoManager==nil || _undoRegistrationDisabled>0)
    return;

   /* Snapshot every primitive so the object can be resurrected even
      after the deletion has been saved (when its row is gone). */
   NSMutableDictionary *snapshot=[NSMutableDictionary dictionary];

   for(NSString *key in [[object entity] propertiesByName])
    [snapshot setObject:CDUndoCapturedValue([object primitiveValueForKey:key]) forKey:key];

   [_undoEventDeleted addObject:[NSDictionary dictionaryWithObjectsAndKeys:
       object,@"object",
       snapshot,@"snapshot",
       [NSNumber numberWithBool:[_insertedObjects containsObject:object]],@"wasInserted",
       nil]];
}

/* One undo operation per change event, registered by
   -_processPendingChanges.  Undoing resurrects the event's deletions,
   restores the event's pre-change values, and removes the event's
   insertions.  Every step goes back through the normal change paths, so
   the redo operation is captured the same way and NSUndoManager files
   it on the redo stack. */
-(void)_registerUndoEventIfNeeded {
   if(_undoManager==nil)
    return;
   if(NSCountMapTable(_undoEventOldValues)==0 &&
      [_undoEventInserted count]==0 && [_undoEventDeleted count]==0)
    return;

   NSMutableArray *updated=[NSMutableArray array];
   NSMapEnumerator state=NSEnumerateMapTable(_undoEventOldValues);
   void *mapKey,*mapValue;

   while(NSNextMapEnumeratorPair(&state,&mapKey,&mapValue))
    [updated addObject:[NSDictionary dictionaryWithObjectsAndKeys:
        (NSManagedObject *)mapKey,@"object",
        (NSMutableDictionary *)mapValue,@"values",
        nil]];
   NSEndMapTableEnumeration(&state);

   /* Keys of its own: "inserted" and the like are the change
      notifications' keys, whose values are sets of objects. */
   NSDictionary *event=[NSDictionary dictionaryWithObjectsAndKeys:
       updated,@"undoUpdated",
       [[_undoEventInserted copy] autorelease],@"undoInserted",
       [[_undoEventDeleted copy] autorelease],@"undoDeleted",
       nil];

   [_undoManager registerUndoWithTarget:self
                               selector:@selector(_undoApplyEvent:)
                                 object:event];
   [self _clearUndoEventCapture];
}

-(void)_undoApplyEvent:(NSDictionary *)event {
   /* Resurrect deletions first so value restores may reference the
      objects again. */
   for(NSDictionary *record in [event objectForKey:@"undoDeleted"]){
    NSManagedObject *object=[record objectForKey:@"object"];
    BOOL             wasInserted=[[record objectForKey:@"wasInserted"] boolValue];

    if(NSMapGet(_objectIdToObject,[object objectID])!=object){
     /* The deletion was saved, and the save let the object go: it is
        brought back as a fresh insertion carrying its old values, under
        the ID it had. */
     if([object managedObjectContext]==nil){
      NSPersistentStore *store=[_storeCoordinator _persistentStoreForObject:object];

      [object _setManagedObjectContext:self];
      [[object objectID] setStoreIdentifier:[store identifier]];
      [[object objectID] setPersistentStore:store];
      [self _registerObject:object];
      [_insertedObjects addObject:object];
      [_updatedObjects addObject:object];
      [self _noteObjectInsertedForUndo:object];
      [_pendingInsertedObjects addObject:object];
      [self _requestProcessPendingChanges];
     }
     else
      [self insertObject:object];

     NSDictionary *snapshot=[record objectForKey:@"snapshot"];

     for(NSString *key in snapshot){
      [object willChangeValueForKey:key];
      [object setPrimitiveValue:CDUndoRestoredValue([snapshot objectForKey:key]) forKey:key];
      [object didChangeValueForKey:key];
     }
    }
    else {
     /* Unsaved deletion: the object still holds its values - just
        unmark it.  Recorded as an insertion for the redo operation, so
        redo deletes it again. */
     [_deletedObjects removeObject:object];
     [_pendingDeletedObjects removeObject:object];

     if(wasInserted){
      [_insertedObjects addObject:object];
      [_pendingInsertedObjects addObject:object];
     }
     else
      [_pendingUpdatedObjects addObject:object];

     [self _noteObjectInsertedForUndo:object];
     [self _requestProcessPendingChanges];
    }
   }

   for(NSDictionary *record in [event objectForKey:@"undoUpdated"]){
    NSManagedObject *object=[record objectForKey:@"object"];
    NSDictionary    *values=[record objectForKey:@"values"];

    for(NSString *key in values){
     [object willChangeValueForKey:key];
     [object setPrimitiveValue:CDUndoRestoredValue([values objectForKey:key]) forKey:key];
     [object didChangeValueForKey:key];
    }
   }

   for(NSManagedObject *object in [[event objectForKey:@"undoInserted"] reverseObjectEnumerator]){
    /* An "inserted" record covers two cases.  A never-saved object (it
       is still insert-pending) is forgotten outright: after undoing its
       insertion the context reports no inserted OR deleted objects, as
       if it had never existed.  An object whose insertion record stems
       from resurrecting an unsaved deletion (redo of a delete) has a
       persisted row, so it must become deletion-pending instead.
       deleteObject: first, so the inverse operation resurrects it
       either way. */
    BOOL neverSaved=[_insertedObjects containsObject:object];

    [self deleteObject:object];

    if(neverSaved){
     [_registeredObjects removeObject:object];
     [_retainedObjects removeObject:object];
     [_insertedObjects removeObject:object];
     [_updatedObjects removeObject:object];
     [_deletedObjects removeObject:object];
     [_pendingInsertedObjects removeObject:object];
     [_pendingUpdatedObjects removeObject:object];
     [_pendingDeletedObjects removeObject:object];
     [self _unmapID:[object objectID]];
    }
   }

   /* Flush now, while the undo manager is still undoing/redoing, so the
      inverse operation registered above lands on the correct stack. */
   [self processPendingChanges];
}

-(void)_object:(NSManagedObject *)object didChangeValueForKey:(NSString *)key {
   /* Its properties' changes only, as the observation it replaces. */
   if([[[object entity] propertiesByName] objectForKey:key]==nil)
    return;
   if(NSMapGet(_objectIdToObject,[object objectID])==object){
    [_updatedObjects addObject:object];

    if(![_pendingInsertedObjects containsObject:object] && ![_pendingDeletedObjects containsObject:object])
     [_pendingUpdatedObjects addObject:object];

    [self _requestProcessPendingChanges];
   }
}

-(BOOL)obtainPermanentIDsForObjects:(NSArray *)objects error:(NSError **)error {
   BOOL result=NO;
   NSPersistentStoreCoordinator *lockedCoordinator=
       (_parentContext==nil)?[self persistentStoreCoordinator]:nil;

   [lockedCoordinator lock];
   NS_DURING
    result=[self _coordinatorLocked_obtainPermanentIDsForObjects:objects error:error];
   NS_HANDLER
    [lockedCoordinator unlock];
    [localException raise];
   NS_ENDHANDLER
   [lockedCoordinator unlock];
   return result;
}

-(BOOL)_coordinatorLocked_obtainPermanentIDsForObjects:(NSArray *)objects error:(NSError **)error {
   /* As on Apple, an object takes the permanent ID its store gives it,
      and the temporary one it had stays temporary.  Relationship values
      of the context's objects that named it by its temporary ID name it by
      the permanent one after.

      Each store is asked once, for all of its objects - a SQL store then
      reserves their keys a block at a time, not one committed update per
      object - and no object takes its ID until every store has given
      them: an error leaves every object with the ID it had. */
   NSMapTable     *objectsByStore=NSCreateMapTable(NSNonOwnedPointerMapKeyCallBacks,NSObjectMapValueCallBacks,0);
   NSMutableArray *stores=[NSMutableArray array];
   NSMutableArray *given=[NSMutableArray array];          /* object, permanent ID, object, ... */
   NSMutableSet   *seen=[NSMutableSet set];
   BOOL            ok=YES;

   for(NSManagedObject *check in objects){
    NSManagedObjectID *checkID=[check objectID];
    NSPersistentStore *store;
    NSMutableArray    *storeObjects;

    if(![checkID isTemporaryID])
     continue;

    store=[checkID persistentStore];
    if(store==nil){
     NSLog(@"internal inconsistency , object had no store %@",check);
     continue;
    }
    storeObjects=NSMapGet(objectsByStore,store);
    if(storeObjects==nil){
     storeObjects=[NSMutableArray array];
     NSMapInsert(objectsByStore,store,storeObjects);
     [stores addObject:store];
    }
    if(![seen containsObject:check]){
     [seen addObject:check];
     [storeObjects addObject:check];
    }
   }

   for(NSPersistentStore *genericStore in stores){
    NSArray *storeObjects=NSMapGet(objectsByStore,genericStore);

    if([genericStore isKindOfClass:[NSIncrementalStore class]]){
     NSError *idError=nil;
     NSArray *permanentIDs=[(NSIncrementalStore *)genericStore obtainPermanentIDsForObjects:storeObjects error:&idError];
     NSUInteger i;

     if([permanentIDs count]!=[storeObjects count]){
      if(error!=NULL)
       *error=idError;
      ok=NO;
      break;
     }
     for(i=0;i<[storeObjects count];i++){
      [given addObject:[storeObjects objectAtIndex:i]];
      [given addObject:[permanentIDs objectAtIndex:i]];
     }
    }
    else {
     NSAtomicStore *store=(NSAtomicStore *)genericStore;

     for(NSManagedObject *check in storeObjects){
      id referenceObject=[store newReferenceObjectForManagedObject:check];

      [given addObject:check];
      [given addObject:[store objectIDForEntity:[check entity] referenceObject:referenceObject]];
      [referenceObject release];
     }
    }
   }
   NSFreeMapTable(objectsByStore);

   if(!ok)
    return NO;

   NSMapTable *replacements=NSCreateMapTable(NSNonOwnedPointerMapKeyCallBacks,NSObjectMapValueCallBacks,0);
   NSUInteger  i;

   for(i=0;i<[given count];i+=2){
    NSManagedObject   *check=[given objectAtIndex:i];
    NSManagedObjectID *checkID=[check objectID];
    NSManagedObjectID *permanentID=[given objectAtIndex:i+1];

    [self _unmapID:checkID];
    NSMapInsert(replacements,checkID,permanentID);
    [check _setObjectID:permanentID];
    [self _mapObject:check forID:permanentID];
   }

   if(NSCountMapTable(replacements)>0){
    for(NSManagedObject *registered in NSAllMapTableValues(_objectIdToObject))
     [registered _replaceObjectIDs:replacements];
   }
   NSFreeMapTable(replacements);

   return YES;
}

/* Applies NSCascadeDeleteRule by deleting destination objects of cascade
   relationships of already-deleted objects, transitively. */
/* The deleted objects whose deletion is this context's to write: all but
   those a merge marked deleted. */
-(NSArray *)_ownDeletedObjects {
   if([_mergedDeletions count]==0)
    return [_deletedObjects allObjects];

   NSMutableSet *own=[NSMutableSet setWithSet:_deletedObjects];

   [own minusSet:_mergedDeletions];
   return [own allObjects];
}

-(void)_propagateCascadeDeletes {
   [self _propagateCascadeDeletesOf:[self _ownDeletedObjects]];
}

-(void)_propagateCascadeDeletesOf:(NSArray *)deletedObjects {
   NSMutableArray *worklist=[NSMutableArray arrayWithArray:deletedObjects];
   NSUInteger      index;

   for(index=0;index<[worklist count];index++){
    NSManagedObject *deleted=[worklist objectAtIndex:index];
    NSDictionary    *relationships=[[deleted entity] relationshipsByName];

    for(NSString *key in relationships){
     NSRelationshipDescription *relationship=[relationships objectForKey:key];

     if([relationship deleteRule]!=NSCascadeDeleteRule)
      continue;

     id value=[deleted primitiveValueForKey:key];

     if(value==nil || value==[NSNull null])
      continue;

     NSSet *relatedIDs=[relationship isToMany]?[[value copy] autorelease]:[NSSet setWithObject:value];

     for(NSManagedObjectID *relatedID in relatedIDs){
      NSManagedObject *related=[self objectWithID:relatedID];

      if(![_deletedObjects containsObject:related]){
       [self deleteObject:related];
       [worklist addObject:related];
      }
     }
    }
   }
}

/* Validates the pending change sets, filling errorp and returning NO on
   the first per-Apple-shaped failure (single error or 1560 multiple). */
-(BOOL)_validateChangesForSave:(NSError **)errorp {
   NSMutableArray *errors=[NSMutableArray array];

   for(NSManagedObject *deleted in [self _ownDeletedObjects]){
    NSError *validationError=nil;

    if(![deleted validateForDelete:&validationError] && validationError!=nil)
     [errors addObject:validationError];
   }

   for(NSManagedObject *inserted in _insertedObjects){
    if([_deletedObjects containsObject:inserted])
     continue;

    NSError *validationError=nil;

    if(![inserted validateForInsert:&validationError] && validationError!=nil){
     if([validationError code]==NSValidationMultipleErrorsError)
      [errors addObjectsFromArray:[[validationError userInfo] objectForKey:NSDetailedErrorsKey]];
     else
      [errors addObject:validationError];
    }
   }

   for(NSManagedObject *updated in _updatedObjects){
    if([_deletedObjects containsObject:updated] || [_insertedObjects containsObject:updated])
     continue;

    NSError *validationError=nil;

    if(![updated validateForUpdate:&validationError] && validationError!=nil){
     if([validationError code]==NSValidationMultipleErrorsError)
      [errors addObjectsFromArray:[[validationError userInfo] objectForKey:NSDetailedErrorsKey]];
     else
      [errors addObject:validationError];
    }
   }

   if([errors count]==0)
    return YES;

   if(errorp!=NULL){
    if([errors count]==1)
     *errorp=[errors objectAtIndex:0];
    else {
     NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];

     [userInfo setObject:errors forKey:NSDetailedErrorsKey];
     [userInfo setObject:@"Multiple validation errors occurred." forKey:NSLocalizedDescriptionKey];
     *errorp=[NSError errorWithDomain:NSCocoaErrorDomain code:NSValidationMultipleErrorsError userInfo:userInfo];
    }
   }

   return NO;
}

/* Optimistic locking: detects rows whose persisted attribute values in an
   atomic store no longer match the snapshot this context last read. */
/* The attribute values of a store node, as a conflict's snapshot. */
static NSDictionary *CDSnapshotOfNode(NSIncrementalStoreNode *node,NSEntityDescription *entity) {
   NSMutableDictionary *snapshot=[NSMutableDictionary dictionary];
   NSDictionary        *attributes=[entity attributesByName];

   for(NSString *name in attributes){
    NSAttributeDescription *attribute=[attributes objectForKey:name];

    if([attribute isTransient])
     continue;

    id value=[node valueForPropertyDescription:attribute];

    if(value!=nil && value!=[NSNull null])
     [snapshot setObject:value forKey:name];
   }
   return snapshot;
}

/* Optimistic locking for incremental stores, as Apple's context does it:
   an object about to be written over or deleted is checked against the
   row's version now.  A row moved on since the object read it -- another
   context, another coordinator, another process -- is a conflict for the
   merge policy, never a silent overwrite.  The save holds the
   coordinator's lock, so no other save on this coordinator comes between
   this check and the write; the store's own version check covers writers
   outside it. */
-(void)_detectIncrementalStoreConflictsInto:(NSMutableArray *)conflicts {
   NSMutableSet   *checked=[NSMutableSet setWithSet:_updatedObjects];
   NSMapTable     *byStore=NSCreateMapTable(NSNonOwnedPointerMapKeyCallBacks,NSObjectMapValueCallBacks,0);
   NSMutableArray *stores=[NSMutableArray array];

   [checked addObjectsFromArray:[self _ownDeletedObjects]];

   for(NSManagedObject *object in checked){
    if([object _storeVersion]==0 || [_insertedObjects containsObject:object] || [[object objectID] isTemporaryID])
     continue;

    NSPersistentStore *store=[[object objectID] persistentStore];

    if(![store isKindOfClass:[NSIncrementalStore class]])
     continue;

    NSMutableArray *objects=NSMapGet(byStore,store);

    if(objects==nil){
     objects=[NSMutableArray array];
     NSMapInsert(byStore,store,objects);
     [stores addObject:store];
    }
    [objects addObject:object];
   }

   /* Each store's rows as they stand: read a few hundred to a query from a
      store that can (a CDRowPrefetchingStore), rather than one each - a
      row missing from them is one deleted, as one not found by
      -newValuesForObjectWithID:withContext:error: is. */
   for(NSIncrementalStore *store in stores){
    NSArray      *objects=NSMapGet(byStore,store);
    NSDictionary *rows=nil;

    if([store respondsToSelector:@selector(_rowsForObjectIDs:)]){
     NSMutableArray *objectIDs=[NSMutableArray arrayWithCapacity:[objects count]];

     for(NSManagedObject *object in objects)
      [objectIDs addObject:[object objectID]];
     rows=[(id<CDRowPrefetchingStore>)store _rowsForObjectIDs:objectIDs];
    }

    for(NSManagedObject *object in objects){
     unsigned long long      version=[object _storeVersion];
     NSIncrementalStoreNode *node;

     if(rows!=nil)
      node=[[rows objectForKey:[object objectID]] retain];
     else {
      NSError *nodeError=nil;

      node=[store newValuesForObjectWithID:[object objectID] withContext:self error:&nodeError];
     }

     unsigned long long current=(node!=nil)?[node version]:0;

     if(node!=nil && current==version){
      [node release];
      continue;
     }

     /* Changed under us, or deleted (a new version of 0). */
     NSDictionary    *row=(node!=nil)?CDSnapshotOfNode(node,[object entity]):nil;
     NSMergeConflict *conflict=[[[NSMergeConflict alloc] initWithSource:object
                                                             newVersion:(NSUInteger)current
                                                             oldVersion:(NSUInteger)version
                                                         cachedSnapshot:row
                                                      persistedSnapshot:row] autorelease];
     NSDictionary    *read=[object _cachedCommittedValues];

     [conflict _setObjectSnapshot:(read!=nil)?read:[NSDictionary dictionary]];
     [conflicts addObject:conflict];
     [node release];
    }
   }
   NSFreeMapTable(byStore);
}

-(NSArray *)_detectSaveConflicts {
   NSMutableArray *conflicts=[NSMutableArray array];

   [self _detectIncrementalStoreConflictsInto:conflicts];

   for(NSManagedObject *updated in _updatedObjects){
    if([_insertedObjects containsObject:updated] || [_deletedObjects containsObject:updated])
     continue;

    NSDictionary *cached=[updated _cachedCommittedValues];

    if(cached==nil)
     continue;

    if(![[[updated objectID] persistentStore] isKindOfClass:[NSAtomicStore class]])
     continue;

    NSAtomicStoreCacheNode *node=[self _cacheNodeForObjectID:[updated objectID]];

    if(node==nil)
     continue;

    NSDictionary        *attributes=[[updated entity] attributesByName];
    NSMutableDictionary *rowCacheSnapshot=[NSMutableDictionary dictionary];
    NSMutableDictionary *objectSnapshot=[NSMutableDictionary dictionary];
    BOOL                 hasConflict=NO;

    for(NSString *key in attributes){
     id rowCacheValue=[node valueForKey:key];
     id committedValue=[cached objectForKey:key];

     if(rowCacheValue!=nil)
      [rowCacheSnapshot setObject:rowCacheValue forKey:key];
     if(committedValue!=nil)
      [objectSnapshot setObject:committedValue forKey:key];

     if(rowCacheValue==committedValue)
      continue;
     if(rowCacheValue!=nil && committedValue!=nil && [rowCacheValue isEqual:committedValue])
      continue;

     hasConflict=YES;
    }

    if(hasConflict){
     /* Apple reports a context-versus-row-cache conflict: cachedSnapshot
        holds the coordinator's (newer) row cache values, objectSnapshot
        holds the (older) committed values the context last read, and
        persistedSnapshot is nil. The atomic stores do not yet track
        per-row optimistic-lock version stamps, so the version numbers
        reflect a single external update (old 1, new 2). */
     NSMergeConflict *conflict=[[[NSMergeConflict alloc] initWithSource:updated
                                                             newVersion:2
                                                             oldVersion:1
                                                         cachedSnapshot:rowCacheSnapshot
                                                      persistedSnapshot:nil] autorelease];
     [conflict _setObjectSnapshot:objectSnapshot];

     [conflicts addObject:conflict];
    }
   }

   return conflicts;
}

/* Resolves save conflicts according to the receiver's merge policy.
   Returns NO (with errorp filled) for the error policy. */
-(BOOL)_resolveSaveConflicts:(NSArray *)conflicts error:(NSError **)errorp {
   if([conflicts count]==0)
    return YES;

   NSMergePolicyType mergeType=NSErrorMergePolicyType;

   if([_mergePolicy isKindOfClass:[NSMergePolicy class]])
    mergeType=[_mergePolicy mergeType];

   switch(mergeType){

    case NSErrorMergePolicyType:{
     if(errorp!=NULL){
      NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];

      [userInfo setObject:@"Could not merge changes." forKey:NSLocalizedDescriptionKey];
      [userInfo setObject:conflicts forKey:NSPersistentStoreSaveConflictsErrorKey];
      *errorp=[NSError errorWithDomain:NSCocoaErrorDomain code:NSManagedObjectMergeError userInfo:userInfo];
     }
     return NO;
    }

    case NSMergeByPropertyStoreTrumpMergePolicyType:
     for(NSMergeConflict *conflict in conflicts){
      NSManagedObject *object=[conflict sourceObject];
      NSDictionary    *committed=[conflict objectSnapshot];
      NSDictionary    *rowCache=[conflict cachedSnapshot];
      NSMutableSet    *keys=[NSMutableSet setWithArray:[committed allKeys]];

      [keys addObjectsFromArray:[rowCache allKeys]];

      for(NSString *key in keys){
       id committedValue=[committed objectForKey:key];
       id rowCacheValue=[rowCache objectForKey:key];

       if(committedValue==rowCacheValue)
        continue;
       if(committedValue!=nil && rowCacheValue!=nil && [committedValue isEqual:rowCacheValue])
        continue;

       /* The store changed this property; its value trumps any
          in-memory change. */
       [object _discardChangedValueForKey:key];
      }

      [object _invalidateCommittedValues];
     }
     return YES;

    case NSMergeByPropertyObjectTrumpMergePolicyType:
     for(NSMergeConflict *conflict in conflicts)
      [[conflict sourceObject] _invalidateCommittedValues];
     return YES;

    case NSOverwriteMergePolicyType:
     /* The in-memory object is written over the persisted version,
        whichever version that now is. */
     for(NSMergeConflict *conflict in conflicts)
      [[conflict sourceObject] _setStoreVersion:0];
     return YES;

    case NSRollbackMergePolicyType:
     for(NSMergeConflict *conflict in conflicts){
      NSManagedObject *object=[conflict sourceObject];

      [object _discardChangedValues];
      [object _invalidateCommittedValues];
      [_updatedObjects removeObject:object];
     }
     return YES;
   }

   return YES;
}

/* Applies NSNullifyDeleteRule semantics: disconnects deleted objects from
   the graph right before they are removed from their stores. */
-(void)_nullifyRelationshipsOfDeletedObjects {
   [self _nullifyRelationshipsOf:[self _ownDeletedObjects] onlyByRule:NO];
}

/* Empties the relationships of deleted objects - every one, at the save,
   or, at the end of an event, those whose rule is nullify, and only those
   that hold anything - which takes each object out of its inverses.  Read
   as cascade reads them, primitively: a deleted object's own accessors
   are not called. */
-(void)_nullifyRelationshipsOf:(NSArray *)deletedObjects onlyByRule:(BOOL)onlyByRule {
   for(NSManagedObject *deleted in deletedObjects){
    NSDictionary *relationships=[[deleted entity] relationshipsByName];

    for(NSString *key in relationships){
     NSRelationshipDescription *relationship=[relationships objectForKey:key];

     if(onlyByRule){
      if([relationship deleteRule]!=NSNullifyDeleteRule)
       continue;

      id value=[deleted primitiveValueForKey:key];

      if(value==nil || value==[NSNull null] || ([relationship isToMany] && [value count]==0))
       continue;
     }
     [deleted _setModeledValue:nil forKey:key];
    }
   }
}

-(BOOL)save:(NSError **)errorp {
   BOOL result=NO;
   NSPersistentStoreCoordinator *lockedCoordinator=
       (_parentContext==nil)?[self persistentStoreCoordinator]:nil;
   NSUInteger attempts;

   /* A store that finds the rows changed under the save (an incremental
      store whose service refuses a stale version) fails it with the
      conflicts, NSPersistentStoreSaveConflictsError; as on Apple, the
      merge policy settles them and the save is tried again. */
   for(attempts=0;;attempts++){
    NSError *error=nil;

    [lockedCoordinator lock];
    NS_DURING
     result=[self _coordinatorLocked_save:&error];
    NS_HANDLER
     [lockedCoordinator unlock];
     [localException raise];
    NS_ENDHANDLER
    [lockedCoordinator unlock];

    if(result || attempts>=2 || ![self _resolveStoreConflictsOf:error]){
     if(!result && errorp!=NULL)
      *errorp=error;
     return result;
    }
   }
}

/* The conflicts a store reported, settled by the merge policy; NO for the
   error policy, for another error, or for conflicts it cannot settle. */
-(BOOL)_resolveStoreConflictsOf:(NSError *)error {
   if(![[error domain] isEqualToString:NSCocoaErrorDomain] ||
      ([error code]!=NSPersistentStoreSaveConflictsError && [error code]!=NSManagedObjectMergeError))
    return NO;

   NSArray *conflicts=[[error userInfo] objectForKey:NSPersistentStoreSaveConflictsErrorKey];

   if([conflicts count]==0 || _mergePolicy==nil)
    return NO;
   if([_mergePolicy isKindOfClass:[NSMergePolicy class]] && [(NSMergePolicy *)_mergePolicy mergeType]==NSErrorMergePolicyType)
    return NO;
   return [_mergePolicy resolveConflicts:conflicts error:NULL];
}

/* --- Nested-context machinery --------------------------------------

   The parent context plays the store's role for a child: fetches take
   their saved-state candidates from the parent's CURRENT state (the
   parent's own unsaved changes included), and a save pushes the
   child's changes into the parent without touching any persistent
   store.  Values cross the boundary as canonical snapshots - the same
   shape committed values use internally: attributes as plain values,
   to-ones as NSManagedObjectIDs, to-manys as collections of IDs -
   which both sides can resolve because object IDs are uniqued by
   pointer across the whole chain. */

-(NSArray *)_executeFetchRequestThroughParent:(NSFetchRequest *)fetchRequest error:(NSError **)error {
   NSManagedObjectContext *parent=_parentContext;
   NSFetchRequestResultType resultType=[fetchRequest resultType];
   NSPredicate *predicate=[fetchRequest predicate];

   /* Dictionary rows reflect saved state only (Apple documents pending
      changes as unsupported there); the parent applies exactly those
      semantics itself, so forward wholesale. */
   if(resultType==NSDictionaryResultType){
    __block NSArray *rows=nil;
    __block NSError *innerError=nil;

    [parent _performAsChainMemberAndWait:^{
      NSError *fetchError=nil;
      rows=[[parent executeFetchRequest:fetchRequest error:&fetchError] retain];
      innerError=[fetchError retain];
     }];
    [rows autorelease];
    [innerError autorelease];
    if(rows==nil && error!=NULL)
     *error=innerError;
    return rows;
   }

   /* Saved-state candidates: the parent's answer, as IDs, unwindowed -
      the child's own overlay happens before the limit applies. */
   NSFetchRequest *inner=[[fetchRequest copy] autorelease];

   [inner setResultType:NSManagedObjectIDResultType];
   [inner setFetchLimit:0];
   [inner setFetchOffset:0];
   [inner setIncludesPendingChanges:YES];   /* the parent's now IS our saved state */

   __block NSArray *parentIDs=nil;
   __block NSError *innerError=nil;

   [parent _performAsChainMemberAndWait:^{
     NSError *fetchError=nil;
     parentIDs=[[parent executeFetchRequest:inner error:&fetchError] retain];
     innerError=[fetchError retain];
    }];
   [parentIDs autorelease];
   [innerError autorelease];
   if(parentIDs==nil){
    if(error!=NULL)
     *error=innerError;
    return nil;
   }

   NSMutableArray *merged=[NSMutableArray array];
   NSMutableSet   *seen=[NSMutableSet set];

   for(NSManagedObjectID *candidateID in parentIDs){
    NSManagedObject *object=[self objectWithID:candidateID];

    if(![seen containsObject:object]){
     [seen addObject:object];
     [merged addObject:object];
    }
   }

   BOOL mergePending=[fetchRequest includesPendingChanges] &&
                     ([_insertedObjects count]>0 || [_updatedObjects count]>0 || [_deletedObjects count]>0);

   NSMutableArray *overlaid=[NSMutableArray array];

   if(!mergePending)
    [overlaid addObjectsFromArray:merged];
   else {
    /* the same overlay the store path applies: drop this context's
       pending deletes, re-test pending updates both ways, add pending
       inserts that match */
    for(NSManagedObject *check in merged){
     if([_deletedObjects containsObject:check])
      continue;
     if(predicate!=nil && [_updatedObjects containsObject:check] &&
        ![predicate evaluateWithObject:check])
      continue;
     [overlaid addObject:check];
    }

    NSMutableSet *additions=[NSMutableSet setWithSet:_updatedObjects];

    [additions unionSet:_insertedObjects];

    for(NSManagedObject *check in additions){
     if([_deletedObjects containsObject:check])
      continue;
     if([seen containsObject:check] && ![overlaid containsObject:check])
      continue;
     if([overlaid containsObject:check])
      continue;
     if(![[check entity] _isKindOfEntity:[fetchRequest entity]])
      continue;
     if(![fetchRequest includesSubentities] &&
        ![[[check entity] name] isEqualToString:[[fetchRequest entity] name]])
      continue;
     if(predicate!=nil && ![predicate evaluateWithObject:check])
      continue;
     [overlaid addObject:check];
    }
   }

   if([[fetchRequest sortDescriptors] count]>0)
    [overlaid sortUsingDescriptors:[fetchRequest sortDescriptors]];

   NSUInteger offset=[fetchRequest fetchOffset],limit=[fetchRequest fetchLimit];

   if(offset>0){
    if(offset>=[overlaid count])
     [overlaid removeAllObjects];
    else
     [overlaid removeObjectsInRange:NSMakeRange(0,offset)];
   }
   if(limit>0 && [overlaid count]>limit)
    [overlaid removeObjectsInRange:NSMakeRange(limit,[overlaid count]-limit)];

   switch(resultType){
    case NSManagedObjectIDResultType: {
     NSMutableArray *ids=[NSMutableArray array];

     for(NSManagedObject *object in overlaid)
      [ids addObject:[object objectID]];
     return ids;
    }

    case NSCountResultType:
     return [NSArray arrayWithObject:[NSNumber numberWithUnsignedInteger:[overlaid count]]];

    default:
     [self _finalizeFetchedObjects:overlaid request:fetchRequest];
     return overlaid;
   }
}

/* Parent-side absorption of one child save, run on the parent's
   queue.  Values arrive as canonical snapshots and are injected
   directly into the counterparts' storage - no undo capture, no inverse
   re-maintenance: the child already maintained inverses, and every
   affected object's final state crosses over explicitly.  The
   counterparts' key-value observers are told of what changes, as
   Apple's are - a to-many's members added or removed - so that a
   binding to the parent sees a child's save. */
-(void)_absorbChildInsertWithID:(NSManagedObjectID *)objectID snapshot:(NSDictionary *)snapshot {
   NSManagedObject *local=[self objectWithID:objectID];

   [local _absorbChangedValuesFromSnapshot:snapshot];
   [local _setFault:NO];
   [_insertedObjects addObject:local];
   [_pendingInsertedObjects addObject:local];
   [self _requestProcessPendingChanges];
}

-(void)_absorbChildUpdateWithID:(NSManagedObjectID *)objectID snapshot:(NSDictionary *)snapshot {
   NSManagedObject *local=[self objectWithID:objectID];
   NSMutableArray  *notices=[NSMutableArray arrayWithArray:[local _changeNoticesForSnapshot:snapshot]];
   NSInteger        i;

   [self _disableUndoRegistration];

   /* A to-many that loses members and gains others loses them first. */
   for(NSDictionary *notice in [[notices copy] autorelease]){
    id between=[notice objectForKey:@"between"];

    if(between==nil || between==[NSNull null])
     continue;

    NSString *key=[notice objectForKey:@"key"];

    [local willChangeValueForKey:key withSetMutation:NSKeyValueMinusSetMutation usingObjects:[notice objectForKey:@"objects"]];
    [local _absorbChangedValuesFromSnapshot:[NSDictionary dictionaryWithObject:between forKey:key]];
    [local didChangeValueForKey:key withSetMutation:NSKeyValueMinusSetMutation usingObjects:[notice objectForKey:@"objects"]];
    [notices removeObjectIdenticalTo:notice];
   }

   for(NSDictionary *notice in notices){
    NSString *key=[notice objectForKey:@"key"];

    if([notice objectForKey:@"mutation"]!=nil)
     [local willChangeValueForKey:key withSetMutation:[[notice objectForKey:@"mutation"] unsignedIntegerValue] usingObjects:[notice objectForKey:@"objects"]];
    else
     [local willChangeValueForKey:key];
   }

   [local _absorbChangedValuesFromSnapshot:snapshot];

   for(i=(NSInteger)[notices count]-1;i>=0;i--){
    NSDictionary *notice=[notices objectAtIndex:(NSUInteger)i];
    NSString     *key=[notice objectForKey:@"key"];

    if([notice objectForKey:@"mutation"]!=nil)
     [local didChangeValueForKey:key withSetMutation:[[notice objectForKey:@"mutation"] unsignedIntegerValue] usingObjects:[notice objectForKey:@"objects"]];
    else
     [local didChangeValueForKey:key];
   }
   [self _enableUndoRegistration];
   if(![_insertedObjects containsObject:local]){
    [_updatedObjects addObject:local];
    if(![_pendingInsertedObjects containsObject:local])
     [_pendingUpdatedObjects addObject:local];
   }
   [self _requestProcessPendingChanges];
}

/* As Apple's: once the save is told, the objects it deleted have no
   context - an object's context going nil is how one tells it is gone -
   and are no longer its registered objects, held or not. */
/* A saved deletion's object is let go of, and is no change of the
   context's: the save emptied its relationships, which counted it as
   updated, but nothing is told of after the save, as on Apple. */
-(void)_detachSavedDeletions:(NSSet *)deleted {
   for(NSManagedObject *object in deleted)
    if([object managedObjectContext]==self){
     [_registeredObjects removeObject:object];
     [_retainedObjects removeObject:object];
     [_updatedObjects removeObject:object];
     [_pendingUpdatedObjects removeObject:object];
     [object _setManagedObjectContext:nil];
    }
}

-(BOOL)_saveToParent:(NSError **)errorp {
   NSManagedObjectContext *parent=_parentContext;
   NSSet                  *mergedDeletions=[[_mergedDeletions copy] autorelease];

   [self processPendingChanges];
   [[NSNotificationCenter defaultCenter] postNotificationName:NSManagedObjectContextWillSaveNotification object:self];

   NSMutableSet *changedObjects=[NSMutableSet setWithSet:_insertedObjects];
   [changedObjects unionSet:_updatedObjects];
   [changedObjects unionSet:_deletedObjects];

   for(NSManagedObject *object in changedObjects)
    [object willSave];

   [self _propagateCascadeDeletes];

   if(![self _validateChangesForSave:errorp])
    return NO;

   [self _nullifyRelationshipsOfDeletedObjects];

   NSMutableSet *notifyInserted=[NSMutableSet set];
   NSMutableSet *notifyUpdated=[NSMutableSet set];
   NSSet        *notifyDeleted=[[_deletedObjects copy] autorelease];

   for(NSManagedObject *check in _insertedObjects)
    if(![_deletedObjects containsObject:check])
     [notifyInserted addObject:check];
   for(NSManagedObject *check in _updatedObjects)
    if(![_deletedObjects containsObject:check] && ![_insertedObjects containsObject:check])
     [notifyUpdated addObject:check];

   /* Snapshots are built on this queue, before crossing over: full
      current values for inserts, changed keys only for updates. */
   NSMapTable *insertSnapshots=[NSMapTable mapTableWithKeyOptions:NSMapTableObjectPointerPersonality
                                                     valueOptions:NSMapTableStrongMemory];
   NSMapTable *updateSnapshots=[NSMapTable mapTableWithKeyOptions:NSMapTableObjectPointerPersonality
                                                     valueOptions:NSMapTableStrongMemory];

   for(NSManagedObject *object in notifyInserted)
    [insertSnapshots setObject:[object _snapshotOfCurrentValuesChangedOnly:NO] forKey:object];
   for(NSManagedObject *object in notifyUpdated)
    [updateSnapshots setObject:[object _snapshotOfCurrentValuesChangedOnly:YES] forKey:object];

   [parent _performAsChainMemberAndWait:^{
     for(NSManagedObject *object in notifyInserted)
      [parent _absorbChildInsertWithID:[object objectID]
                              snapshot:[insertSnapshots objectForKey:object]];
     for(NSManagedObject *object in notifyUpdated)
      [parent _absorbChildUpdateWithID:[object objectID]
                              snapshot:[updateSnapshots objectForKey:object]];
     for(NSManagedObject *object in notifyDeleted){
      NSManagedObjectID *deletedID=[object objectID];

      /* deleted by a merge: the parent learns of it as this context did */
      if([mergedDeletions containsObject:object])
       continue;

      /* an object born and deleted in the child never reached the
         parent; there is nothing to delete there */
      if([deletedID isTemporaryID] && [parent objectRegisteredForID:deletedID]==nil)
       continue;

      NSManagedObject *local=[parent objectWithID:deletedID];

      [parent deleteObject:local];
     }
    }];

   /* Child bookkeeping: deletes drop out; inserts and updates become
      this context's clean base state - committed values are seeded
      from the very snapshots that crossed over (NOT invalidated: a
      re-realize would ask the store, which does not have this data
      until the root saves). */
   for(NSManagedObject *deleted in _deletedObjects){
    [self _unmapID:[deleted objectID]];
    [_insertedObjects removeObject:deleted];
    [_updatedObjects removeObject:deleted];
   }
   [_deletedObjects removeAllObjects];
   [_deletionsToPropagate removeAllObjects];
   [_mergedDeletions removeAllObjects];

   for(NSManagedObject *object in notifyInserted)
    [object _promoteCurrentValuesToCommitted:[insertSnapshots objectForKey:object]];
   for(NSManagedObject *object in notifyUpdated)
    [object _promoteCurrentValuesToCommitted:nil];

   [_insertedObjects removeAllObjects];
   [_updatedObjects removeAllObjects];

   for(NSManagedObject *object in notifyInserted)
    [object didSave];
   for(NSManagedObject *object in notifyUpdated)
    [object didSave];
   for(NSManagedObject *object in notifyDeleted)
    [object didSave];

   NSMutableDictionary *notifyInfo=[NSMutableDictionary dictionary];

   [notifyInfo setObject:notifyInserted forKey:NSInsertedObjectsKey];
   [notifyInfo setObject:notifyUpdated forKey:NSUpdatedObjectsKey];
   [notifyInfo setObject:notifyDeleted forKey:NSDeletedObjectsKey];

   [[NSNotificationCenter defaultCenter] postNotificationName:NSManagedObjectContextDidSaveNotification object:self userInfo:notifyInfo];
   [self _detachSavedDeletions:notifyDeleted];

   return YES;
}

/* Whether the given store persists the object the ID names.  Pointer
   identity covers the ordinary case; the identifier comparison covers
   IDs that came from ANOTHER coordinator's store instance on the same
   store file (same store UUID) - object IDs are interchangeable across
   stacks on Apple (the persistent-history multi-writer arrangement),
   and the save must not silently drop such objects. */
static BOOL CDStoreServesObjectID(NSPersistentStore *store,NSManagedObjectID *objectID){
   if([objectID persistentStore]==store)
    return YES;

   NSString *identifier=[objectID storeIdentifier];

   return identifier!=nil && [identifier isEqualToString:[store identifier]];
}

/* The committed values of the objects a save wrote, read back from their
   stores: those of a store that reads many rows at once (a
   CDRowPrefetchingStore) a few hundred rows to a query, not one each. */
-(void)_resetCommittedValuesOfSavedObjects:(NSSet *)saved {
   NSMapTable     *byStore=NSCreateMapTable(NSNonOwnedPointerMapKeyCallBacks,NSObjectMapValueCallBacks,0);
   NSMutableArray *stores=[NSMutableArray array];

   for(NSManagedObject *object in saved){
    NSPersistentStore *store=[[object objectID] persistentStore];

    if(![store respondsToSelector:@selector(_rowsForObjectIDs:)] || ![store respondsToSelector:@selector(_writeGeneration)]){
     [object _resetCommittedValuesAfterSaveFromRow:nil generation:0];
     continue;
    }

    NSMutableArray *objects=NSMapGet(byStore,store);

    if(objects==nil){
     objects=[NSMutableArray array];
     NSMapInsert(byStore,store,objects);
     [stores addObject:store];
    }
    [objects addObject:object];
   }

   for(NSPersistentStore *store in stores){
    id<CDRowPrefetchingStore> reader=(id<CDRowPrefetchingStore>)store;
    NSArray                  *objects=NSMapGet(byStore,store);
    NSMutableArray           *objectIDs=[NSMutableArray arrayWithCapacity:[objects count]];

    for(NSManagedObject *object in objects)
     [objectIDs addObject:[object objectID]];

    unsigned long long generation=[reader _writeGeneration];
    NSDictionary      *rows=[reader _rowsForObjectIDs:objectIDs];

    for(NSManagedObject *object in objects)
     [object _resetCommittedValuesAfterSaveFromRow:[rows objectForKey:[object objectID]] generation:generation];
   }
   NSFreeMapTable(byStore);
}

/* A save the stores did not take leaves the context's changes as they
   were: its inserted and updated objects, and its deleted objects on the
   map again - only the permanent IDs its inserts took remain theirs. */
-(void)_restoreChangesOfFailedSaveInserted:(NSSet *)inserted updated:(NSSet *)updated {
   [_insertedObjects setSet:inserted];
   [_updatedObjects setSet:updated];
   for(NSManagedObject *deleted in _deletedObjects)
    [self _mapObject:deleted forID:[deleted objectID]];
}

-(BOOL)_coordinatorLocked_save:(NSError **)errorp {
   if(_parentContext!=nil)
    return [self _saveToParent:errorp];

   NSMutableArray *errors=[NSMutableArray array];
   NSMutableArray *errorStores=[NSMutableArray array];
   NSError        *idError=nil;
   NSMutableSet   *affectedStores=[NSMutableSet set];
   NSMutableSet   *incrementalInserted=[NSMutableSet set];
   NSMutableSet   *incrementalUpdated=[NSMutableSet set];
   NSMutableSet   *incrementalDeleted=[NSMutableSet set];

   /* Apple flushes pending changes (and thus posts the objects-did-change
      notification) before the save begins. */
   [self processPendingChanges];

   [[NSNotificationCenter defaultCenter] postNotificationName:NSManagedObjectContextWillSaveNotification object:self];

   /* Lifecycle: give every changed object a chance to react before
      validation and the actual write. */
   NSMutableSet *changedObjects=[NSMutableSet setWithSet:_insertedObjects];
   [changedObjects unionSet:_updatedObjects];
   [changedObjects unionSet:_deletedObjects];

   for(NSManagedObject *object in changedObjects)
    [object willSave];

   [self _propagateCascadeDeletes];

   if(![self _validateChangesForSave:errorp])
    return NO;

   if(![self _resolveSaveConflicts:[self _detectSaveConflicts] error:errorp])
    return NO;

   [self _nullifyRelationshipsOfDeletedObjects];

   /* Snapshots for the did-save notification and -didSave callbacks. */
   NSMutableSet *notifyInserted=[NSMutableSet set];
   NSMutableSet *notifyUpdated=[NSMutableSet set];
   NSSet        *notifyDeleted=[[_deletedObjects copy] autorelease];

   for(NSManagedObject *check in _insertedObjects)
    if(![_deletedObjects containsObject:check])
     [notifyInserted addObject:check];

   for(NSManagedObject *check in _updatedObjects)
    if(![_deletedObjects containsObject:check] && ![_insertedObjects containsObject:check])
     [notifyUpdated addObject:check];

   /* Capture the change sets destined for incremental stores before the
      bookkeeping below mutates them. */
   for(NSManagedObject *check in _insertedObjects){
    if([_deletedObjects containsObject:check])
     continue;
    if([[[check objectID] persistentStore] isKindOfClass:[NSIncrementalStore class]])
     [incrementalInserted addObject:check];
   }

   for(NSManagedObject *check in _updatedObjects){
    if([_deletedObjects containsObject:check] || [_insertedObjects containsObject:check])
     continue;
    if([[[check objectID] persistentStore] isKindOfClass:[NSIncrementalStore class]])
     [incrementalUpdated addObject:check];
   }

   for(NSManagedObject *check in [self _ownDeletedObjects]){
    if([[check objectID] isTemporaryID])
     continue;
    if([[[check objectID] persistentStore] isKindOfClass:[NSIncrementalStore class]])
     [incrementalDeleted addObject:check];
   }

   /* The change sets as they stand, for a save that fails from here on:
      the bookkeeping below takes the inserts out and the deletions off
      the map before the stores answer, and a save retried once a merge
      policy settles conflicts - or saved again by the application - must
      still insert what it inserted and delete what it deleted. */
   NSSet *insertedBeforeWrite=[[_insertedObjects copy] autorelease];
   NSSet *updatedBeforeWrite=[[_updatedObjects copy] autorelease];

   for(NSManagedObject *deleted in _deletedObjects){
    NSPersistentStore *store=[_storeCoordinator _persistentStoreForObject:deleted];

    if([store isKindOfClass:[NSAtomicStore class]]){
     NSAtomicStore          *atomicStore=(NSAtomicStore *)store;
     NSAtomicStoreCacheNode *node=[atomicStore cacheNodeForObjectID:[deleted objectID]];
    
     if(node!=nil){
      NSSet *nodeSet=[NSSet setWithObject:node];

      [atomicStore willRemoveCacheNodes:nodeSet];
      [atomicStore _removeCacheNodes:nodeSet];
     }
    }

    [affectedStores addObject:store];
    
    [self _unmapID:[deleted objectID]];

    [_insertedObjects removeObject:deleted];
    [_updatedObjects removeObject:deleted];
   }

   if(![self obtainPermanentIDsForObjects:[_insertedObjects allObjects] error:&idError]){
    NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];

    [self _restoreChangesOfFailedSaveInserted:insertedBeforeWrite updated:updatedBeforeWrite];
   
    [userInfo setObject:@"obtainPermanentIDsForObjects failed" forKey:NSLocalizedDescriptionKey];
   
    /* As on Apple, the store's own error, when it gave one. */
    if(errorp!=NULL)
     *errorp=(idError!=nil)?idError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreIncompleteSaveError userInfo:userInfo];
     
    return NO;
   }

   for(NSManagedObject *inserted in _insertedObjects){
    NSPersistentStore *store=[_storeCoordinator _persistentStoreForObject:inserted];

    if([store isKindOfClass:[NSAtomicStore class]]){
     NSAtomicStore          *atomicStore=(NSAtomicStore *)store;
     NSAtomicStoreCacheNode *node=[atomicStore newCacheNodeForManagedObject:inserted];
    
     [atomicStore addCacheNodes:[NSSet setWithObject:node]];
    }
    
    [affectedStores addObject:store];
   }

   /* A new node is empty: the updated objects' loop below fills it for an
      object inserted here, whose values made it updated too, but one that
      came from a child's save is inserted only.  Its node is filled now,
      once every inserted object has one to refer to. */
   for(NSManagedObject *inserted in _insertedObjects){
    NSPersistentStore *store=[_storeCoordinator _persistentStoreForObject:inserted];

    if([store isKindOfClass:[NSAtomicStore class]] && ![_updatedObjects containsObject:inserted]){
     NSAtomicStore *atomicStore=(NSAtomicStore *)store;

     [atomicStore updateCacheNode:[atomicStore cacheNodeForObjectID:[inserted objectID]] fromManagedObject:inserted];
    }
   }

   [_insertedObjects removeAllObjects];
   
   for(NSManagedObject *updated in _updatedObjects){
    NSPersistentStore *store=[_storeCoordinator _persistentStoreForObject:updated];

    if([store isKindOfClass:[NSAtomicStore class]]){
     NSAtomicStore          *atomicStore=(NSAtomicStore *)store;
     NSAtomicStoreCacheNode *node=[atomicStore cacheNodeForObjectID:[updated objectID]];

     [atomicStore updateCacheNode:node fromManagedObject:updated];
    }

    [affectedStores addObject:store];
   }
   
   /* Apple sends a save changes request to every incremental store on
      save, even when the change sets destined for that store are empty. */
   for(NSPersistentStore *store in [_storeCoordinator persistentStores])
    if([store isKindOfClass:[NSIncrementalStore class]])
     [affectedStores addObject:store];
   
   for(NSPersistentStore *store in affectedStores){
    NSError           *saveError=nil;
    
    if([store isKindOfClass:[NSAtomicStore class]]){
     NSAtomicStore *atomicStore=(NSAtomicStore *)store;
     
     if(![atomicStore save:&saveError]){
      [errorStores addObject:atomicStore];
      [errors addObject:saveError];
     }
    }
    else if([store isKindOfClass:[NSIncrementalStore class]]){
     NSIncrementalStore *incrementalStore=(NSIncrementalStore *)store;
     NSMutableSet       *storeInserted=[NSMutableSet set];
     NSMutableSet       *storeUpdated=[NSMutableSet set];
     NSMutableSet       *storeDeleted=[NSMutableSet set];

     for(NSManagedObject *check in incrementalInserted)
      if(CDStoreServesObjectID(store,[check objectID]))
       [storeInserted addObject:check];
     for(NSManagedObject *check in incrementalUpdated)
      if(CDStoreServesObjectID(store,[check objectID]))
       [storeUpdated addObject:check];
     for(NSManagedObject *check in incrementalDeleted)
      if(CDStoreServesObjectID(store,[check objectID]))
       [storeDeleted addObject:check];

     NSSaveChangesRequest *request=[[[NSSaveChangesRequest alloc] initWithInsertedObjects:storeInserted updatedObjects:storeUpdated deletedObjects:storeDeleted lockedObjects:nil] autorelease];

     if([incrementalStore executeRequest:request withContext:self error:&saveError]==nil){
      [errorStores addObject:incrementalStore];

      if(saveError!=nil)
       [errors addObject:saveError];
     }
    }
   }

   if([errors count]==0){
    [_updatedObjects removeAllObjects];
    [_deletedObjects removeAllObjects];
    [_deletionsToPropagate removeAllObjects];
    [_mergedDeletions removeAllObjects];

    /* Fold the saved changes into the committed snapshots so that
       -changedValues is empty and -committedValuesForKeys: reflects the
       persisted state. */
    NSMutableSet *saved=[NSMutableSet setWithSet:notifyInserted];
    [saved unionSet:notifyUpdated];

    /* Re-realize the committed snapshot NOW rather than lazily on the
       next read (the round trip also picks up store-computed derived
       values).  Apple keeps saved objects materialized, so rows later
       changed behind the context's back - batch requests, other
       processes - leave these objects STALE until they are refreshed
       or merged; a lazy re-read would instead make them accidentally
       see such changes.  Transient property values, which the store
       round trip knows nothing about, are carried across. */
    /* The rows written are read back below, and a deleted one is gone:
       the coordinator's row cache is told not to answer for them. */
    for(NSManagedObject *object in saved)
     [[_storeCoordinator _rowCache] forgetRowForObjectID:[object objectID]];
    for(NSManagedObject *object in notifyDeleted)
     [[_storeCoordinator _rowCache] forgetRowForObjectID:[object objectID]];
    [self _resetCommittedValuesOfSavedObjects:saved];

    for(NSManagedObject *object in saved)
     [object didSave];
    for(NSManagedObject *object in notifyDeleted)
     [object didSave];

    NSMutableDictionary *notifyInfo=[NSMutableDictionary dictionary];

    [notifyInfo setObject:notifyInserted forKey:NSInsertedObjectsKey];
    [notifyInfo setObject:notifyUpdated forKey:NSUpdatedObjectsKey];
    [notifyInfo setObject:notifyDeleted forKey:NSDeletedObjectsKey];

    [[NSNotificationCenter defaultCenter] postNotificationName:NSManagedObjectContextDidSaveNotification object:self userInfo:notifyInfo];
    [self _detachSavedDeletions:notifyDeleted];

    return YES;
   }
  
   [self _restoreChangesOfFailedSaveInserted:insertedBeforeWrite updated:updatedBeforeWrite];

   /* As on Apple, one store's error is the save's, as it is: its domain,
      code and userInfo are what the application reads.  Errors of several
      stores are gathered under one. */
   if([errors count]==1){
    if(errorp!=NULL)
     *errorp=[errors objectAtIndex:0];
    return NO;
   }

   NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];
   
   [userInfo setObject:@"Unable to save managed object context" forKey:NSLocalizedDescriptionKey];
   [userInfo setObject:errorStores forKey:NSAffectedStoresErrorKey];
   [userInfo setObject:errors forKey:NSDetailedErrorsKey];
   
   if(errorp!=NULL)
    *errorp=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreIncompleteSaveError userInfo:userInfo];
  
   return NO;
}

/* The batch-request companion to mergeChangesFromContextDidSaveNotification:
   the dictionary carries arrays of NSManagedObjectIDs (as produced by
   the batch results' ObjectIDs result types) under NSInsertedObjectsKey /
   NSUpdatedObjectsKey / NSDeletedObjectsKey, and each context is told
   on its own queue.  Inserts surface through objectsDidChange, updates
   refresh any registered instance from the store, and deletes mark
   registered instances deleted, mirroring the instance method. */
+(void)mergeChangesFromRemoteContextSave:(NSDictionary *)changeNotificationData intoContexts:(NSArray *)contexts {
   for(NSManagedObjectContext *context in contexts){
    [context _performAsChainMemberAndWait:^{
      for(NSManagedObjectID *objectID in [changeNotificationData objectForKey:NSInsertedObjectsKey]){
       NSManagedObject *local=[context objectWithID:objectID];

       if(local!=nil){
        [context->_pendingInsertedObjects addObject:local];
        [context _requestProcessPendingChanges];
       }
      }

      for(NSManagedObjectID *objectID in [changeNotificationData objectForKey:NSUpdatedObjectsKey]){
       NSManagedObject *local=[context objectRegisteredForID:objectID];

       /* Changed in the store: the row the coordinator keeps is not
          the row any more. */
       [[[context persistentStoreCoordinator] _rowCache] forgetRowForObjectID:objectID];
       if(local!=nil)
        [context refreshObject:local mergeChanges:YES];
      }

      for(NSManagedObjectID *objectID in [changeNotificationData objectForKey:NSDeletedObjectsKey]){
       NSManagedObject *local=[context objectRegisteredForID:objectID];

       [[[context persistentStoreCoordinator] _rowCache] forgetRowForObjectID:objectID];

       if(local!=nil){
        [local _discardChangedValues];

        [context->_insertedObjects removeObject:local];
        [context->_updatedObjects removeObject:local];
        [context->_deletedObjects addObject:local];
        [context->_mergedDeletions addObject:local];

        [context->_pendingDeletedObjects addObject:local];
        [context->_pendingInsertedObjects removeObject:local];
        [context->_pendingUpdatedObjects removeObject:local];
        [context _requestProcessPendingChanges];
       }
      }

      /* Told of at once, as by -mergeChangesFromContextDidSaveNotification:. */
      [context processPendingChanges];
     }];
   }
}

/* Both userInfo dialects are understood: the DidSave keys carry
   NSManagedObjects (as posted by a saving context), the *ObjectIDsKey
   keys carry bare NSManagedObjectIDs (as built by
   -[NSPersistentHistoryTransaction objectIDNotification]). */
-(void)_mergeInsertedObjectIDs:(id)insertedIDs updatedObjectIDs:(id)updatedIDs deletedObjectIDs:(id)deletedIDs {
   for(NSManagedObjectID *objectID in insertedIDs){
    /* Registers a fault for the newly saved object in the receiver and
       surfaces it through the receiver's objects-did-change
       notification - fetched-results-style observers learn about
       merged inserts exactly this way on Apple.  (Nothing retains the
       fault beyond that unless retainsRegisteredObjects is set.) */
    NSManagedObject *local=[self objectWithID:objectID];

    if(local!=nil){
     [_pendingInsertedObjects addObject:local];
     [self _requestProcessPendingChanges];
    }
   }

   for(NSManagedObjectID *objectID in updatedIDs){
    NSManagedObject *local=[self objectRegisteredForID:objectID];

    /* Changed in the store: the row the coordinator keeps is not the row
       any more. */
    if(_parentContext==nil)
     [[_storeCoordinator _rowCache] forgetRowForObjectID:objectID];
    if(local!=nil)
     [self refreshObject:local mergeChanges:YES];
   }

   for(NSManagedObjectID *objectID in deletedIDs){
    NSManagedObject *local=[self objectRegisteredForID:objectID];

    if(_parentContext==nil)
     [[_storeCoordinator _rowCache] forgetRowForObjectID:objectID];

    if(local!=nil){
     /* Apple keeps the local instance registered and materialized (its
        committed values remain readable) but marks it as deleted in the
        receiving context; it is not turned into a fault. */
     [local _discardChangedValues];

     [_insertedObjects removeObject:local];
     [_updatedObjects removeObject:local];
     [_deletedObjects addObject:local];
     [_mergedDeletions addObject:local];

     [_pendingDeletedObjects addObject:local];
     [_pendingInsertedObjects removeObject:local];
     [_pendingUpdatedObjects removeObject:local];
     [self _requestProcessPendingChanges];
    }
   }
}

static id objectIDsFromObjects(id objects){
   NSMutableArray *result=[NSMutableArray array];

   for(NSManagedObject *object in objects)
    [result addObject:[object objectID]];
   return result;
}

-(void)mergeChangesFromContextDidSaveNotification:(NSNotification *)notification {
   NSDictionary *userInfo=[notification userInfo];
   id insertedIDs=[userInfo objectForKey:NSInsertedObjectIDsKey];
   id updatedIDs=[userInfo objectForKey:NSUpdatedObjectIDsKey];
   id deletedIDs=[userInfo objectForKey:NSDeletedObjectIDsKey];

   if(insertedIDs==nil)
    insertedIDs=objectIDsFromObjects([userInfo objectForKey:NSInsertedObjectsKey]);
   if(updatedIDs==nil)
    updatedIDs=objectIDsFromObjects([userInfo objectForKey:NSUpdatedObjectsKey]);
   if(deletedIDs==nil)
    deletedIDs=objectIDsFromObjects([userInfo objectForKey:NSDeletedObjectsKey]);

   [self _mergeInsertedObjectIDs:insertedIDs updatedObjectIDs:updatedIDs deletedObjectIDs:deletedIDs];

   /* As Apple's: the merge is told of at once, with whatever else was
      pending, before it returns - not as the event ends. */
   [self processPendingChanges];
}


-(BOOL)commitEditing {
   NSUnimplementedMethod();
   return NO;
}

-(void)commitEditingWithDelegate:(id)delegate didCommitSelector:(SEL)didCommitSelector contextInfo:(void *)contextInfo {
   NSUnimplementedMethod();
}


-(void)discardEditing {
   NSUnimplementedMethod();
}


-(void)objectDidBeginEditing:(id)editor {
   NSUnimplementedMethod();
}


-(void)objectDidEndEditing:(id)editor {
   NSUnimplementedMethod();
}

@end
