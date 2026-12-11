/* Copyright (c) 2008 Dan Knapp
   Portions Copyright (c) Christopher J. W. Lloyd / Cocotron Project (https://github.com/cjwl/cocotron)

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#import <Foundation/NSLock.h>
#import <CoreData/CoreDataExports.h>

@class NSManagedObjectModel, NSPersistentStore, NSPersistentStoreDescription, NSManagedObjectID, NSMutableArray, NSLock, NSDictionary, NSArray, NSError, NSURL;

COREDATA_EXPORT NSString *const NSStoreTypeKey;
COREDATA_EXPORT NSString *const NSStoreUUIDKey;
COREDATA_EXPORT NSString *const NSStoreModelVersionHashesKey;
COREDATA_EXPORT NSString *const NSStoreModelVersionIdentifiersKey;

COREDATA_EXPORT NSString *const NSXMLStoreType;
COREDATA_EXPORT NSString *const NSSQLiteStoreType;
COREDATA_EXPORT NSString *const NSInMemoryStoreType;
COREDATA_EXPORT NSString *const NSMigratePersistentStoresAutomaticallyOption;
COREDATA_EXPORT NSString *const NSReadOnlyPersistentStoreOption;
COREDATA_EXPORT NSString *const NSInferMappingModelAutomaticallyOption;
COREDATA_EXPORT NSString *const NSIgnorePersistentStoreVersioningOption;
/* A SQLite store added with this set to YES rebuilds its file (VACUUM),
   giving back the space of deleted rows.  Other stores ignore it. */
COREDATA_EXPORT NSString *const NSSQLiteManualVacuumOption;
/* Not Apple's.  The coordinator keeps the rows of the framework's own
   stores (SQLite, PostgreSQL, MySQL) while some context holds their
   objects, as Apple's does its SQLite store's.  Such a store added
   with CDRowCacheRetainedRowsOption, an NSNumber, has that many of the
   rows no context holds any longer kept as well, the least recently let
   go of forgotten first - so that contexts made and let go of one after
   another, as a server makes one for each request, fill their faults
   without reading the store.  With CDRowCacheRetentionIntervalOption, an
   NSNumber of seconds, none read longer ago than that is used; without
   it, a row kept is used until a save, fetch or merge of this
   coordinator's reads it again or forgets it, or a context's
   stalenessInterval refuses it - another coordinator's or process's
   writes are not seen till then. */
COREDATA_EXPORT NSString *const CDRowCacheRetainedRowsOption;
COREDATA_EXPORT NSString *const CDRowCacheRetentionIntervalOption;

COREDATA_EXPORT NSString *const NSPersistentStoreCoordinatorStoresDidChangeNotification;
COREDATA_EXPORT NSString *const NSAddedPersistentStoresKey;
COREDATA_EXPORT NSString *const NSRemovedPersistentStoresKey;
COREDATA_EXPORT NSString *const NSUUIDChangedPersistentStoresKey;

/* Persistent history tracking.  Adding a store with
   NSPersistentHistoryTrackingKey set to a truthy NSNumber makes the
   SQLite store record every save and batch operation; with
   NSPersistentStoreRemoteChangeNotificationPostOptionKey also set, the
   coordinator posts NSPersistentStoreRemoteChangeNotification (object:
   the coordinator) after each recorded change, whose userInfo carries
   the store's new history token under NSPersistentHistoryTokenKey. */
COREDATA_EXPORT NSString *const NSPersistentHistoryTrackingKey;
COREDATA_EXPORT NSString *const NSPersistentStoreRemoteChangeNotificationPostOptionKey;
COREDATA_EXPORT NSString *const NSPersistentStoreRemoteChangeNotification;
COREDATA_EXPORT NSString *const NSPersistentHistoryTokenKey;

@class NSPersistentHistoryToken;

@interface NSPersistentStoreCoordinator : NSObject <NSLocking> {
    /* Recursive, so the serialization brackets around store access can
       nest (a fetch that fires a fault re-enters through the object's
       store round trip).  One coordinator serves many queue-confined
       contexts on different threads; all store traffic is serialized
       through this lock. */
    NSRecursiveLock *_lock;
    NSManagedObjectModel *_model;
    NSMutableArray *_stores;
    /* The rows its own stores answered, while some context holds
       their objects (CDRowCache.h). */
    id _rowCache;
}

+ (NSDictionary *)registeredStoreTypes;
+ (void)registerStoreClass:(Class)storeClass forStoreType:(NSString *)storeType;

- initWithManagedObjectModel:(NSManagedObjectModel *)model;

- (NSManagedObjectModel *)managedObjectModel;

- (NSPersistentStore *)addPersistentStoreWithType:(NSString *)storeType configuration:(NSString *)configuration URL:(NSURL *)storeURL options:(NSDictionary *)options error:(NSError **)error;

/* Adds the store the description describes, making its file's directory
   if there is none, and calls the handler with the description and the
   error, if it failed.  As on Apple: a description that adds its store
   synchronously (the default) has the handler called before this
   returns; one that adds it asynchronously has the store added on a
   background queue, and the handler called on the main queue if this
   was called on the main thread. */
- (void)addPersistentStoreWithDescription:(NSPersistentStoreDescription *)description completionHandler:(void (^)(NSPersistentStoreDescription *description, NSError *error))handler;

- (BOOL)setURL:(NSURL *)url forPersistentStore:(NSPersistentStore *)store;

- (BOOL)removePersistentStore:(NSPersistentStore *)store error:(NSError **)error;
- (NSPersistentStore *)migratePersistentStore:(NSPersistentStore *)store toURL:(NSURL *)URL options:(NSDictionary *)options withType:(NSString *)storeType error:(NSError **)error;

/* Empties the store of storeType at URL, as Apple's do: a SQLite store's
   database is left empty in its file (so that a connection still open to
   it sees an empty store, and the next one makes the schema again) and
   what it keeps beside the file goes; a store of another type is
   removed.  YES when there was nothing there. */
- (BOOL)destroyPersistentStoreAtURL:(NSURL *)URL withType:(NSString *)storeType options:(NSDictionary *)options error:(NSError **)error;

/* Makes the store at destinationURL a copy of the one at sourceURL: a
   SQLite store's database (its UUID too) and what it keeps beside its
   file; a file store's file; the objects of a store of any other type.
   The destination need not exist; the source must. */
- (BOOL)replacePersistentStoreAtURL:(NSURL *)destinationURL destinationOptions:(NSDictionary *)destinationOptions withPersistentStoreFromURL:(NSURL *)sourceURL sourceOptions:(NSDictionary *)sourceOptions storeType:(NSString *)storeType error:(NSError **)error;
- (NSArray *)persistentStores;
- (NSPersistentStore *)persistentStoreForURL:(NSURL *)URL;
- (NSURL *)URLForPersistentStore:(NSPersistentStore *)store;

- (NSManagedObjectID *)managedObjectIDForURIRepresentation:(NSURL *)URL;

- (void)lock;
- (BOOL)tryLock;
- (void)unlock;

/* The combined position of the given history-tracking stores (all of
   the coordinator's stores when the array is nil); nil when none of
   them track history. */
- (NSPersistentHistoryToken *)currentPersistentHistoryTokenFromStores:(NSArray *)stores;

- (NSDictionary *)metadataForPersistentStore:(NSPersistentStore *)store;
- (void)setMetadata:(NSDictionary *)metadata forPersistentStore:(NSPersistentStore *)store;
+ (BOOL)setMetadata:(NSDictionary *)metadata forPersistentStoreOfType:(NSString *)storeType URL:(NSURL *)url error:(NSError **)error;
+ (NSDictionary *)metadataForPersistentStoreOfType:(NSString *)storeType URL:(NSURL *)url error:(NSError **)error;
/* The same, as Apple has had them since macOS 10.11 and iOS 9 (and
   recommends over the two above).  The options are those the store would
   be opened with, and they are handed to the store class, which for a
   store whose URL names a database rather than a store - a SQL backend,
   told its schema in its options - is what decides which store is
   answered about.  The forms without options mean "with no options",
   which for such a backend is the connection's default schema. */
+ (NSDictionary *)metadataForPersistentStoreOfType:(NSString *)storeType URL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error;
+ (BOOL)setMetadata:(NSDictionary *)metadata forPersistentStoreOfType:(NSString *)storeType URL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error;

@end
