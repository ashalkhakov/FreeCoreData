/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import <CoreData/NSIncrementalStore.h>

@class NSMutableDictionary, NSMutableArray, NSDictionary, NSString, NSURL, NSError;

/* SQLite-backed incremental store (NSSQLiteStoreType).

   The on-disk layout follows the schema used by Apple's SQLite store:

   - Z_METADATA(Z_VERSION, Z_UUID, Z_PLIST) — a single row holding the store
     format version, the store UUID and a binary property list with the rest
     of the store metadata (including the model version hashes used for
     migration/compatibility checks).
   - Z_PRIMARYKEY(Z_ENT, Z_NAME, Z_SUPER, Z_MAX) — one row per entity in the
     model: the entity's numeric ID, its name, the ID of its superentity (0
     for root entities) and the highest primary key handed out so far.
   - One table per root entity named Z<ENTITYNAME> (uppercased), with the
     columns Z_PK (primary key), Z_ENT (entity discriminator for
     subentities), Z_OPT (optimistic-locking version) and one Z<NAME>
     (uppercased) column per attribute and to-one relationship in the
     entity subtree.  To-many relationships with a to-one inverse are
     stored as the foreign key on the destination table; many-to-many
     relationships use a Z_<ENT><NAME> join table.

   Object IDs use Apple's URI form: x-coredata://<UUID>/<Entity>/p<Z_PK>. */
@interface NSSQLitePersistentStore : NSIncrementalStore {
    void *_database;
    NSMutableDictionary *_entityIDs; /* entity name -> NSNumber (Z_ENT) */
    NSMutableDictionary *_entityNamesByID; /* NSNumber (Z_ENT) -> entity name */

    /* Persistent history (NSPersistentHistoryTrackingKey): saves and
       batch operations are recorded in Z_ATRANSACTION/Z_ACHANGE
       (mirroring Apple's ATRANSACTION/ACHANGE tables). */
    BOOL _historyTracking;
    BOOL _postsRemoteChangeNotification;

    /* How many writes the store has made: a row a fetch handed an object
       is used only if none has been made since (see -_writeGeneration). */
    unsigned long long _writeGeneration;

    /* External binary data (see allowsExternalBinaryDataStorage): where
       it is kept (CDExternalDataStoreOption, or files beside the store),
       the names the request being executed has written, taken away again
       if it fails, and those of the values it replaced or deleted, taken
       away when it succeeds. */
    id _externalDataStore;
    NSMutableArray *_externalDataWritten;
    NSMutableArray *_externalDataReleased;

    /* Saves to go before the free pages are looked at again (see
       -_givePagesBackAfterSave). */
    long long _savesBeforeMaintenance;

    /* How a row of each entity is written, by entity name: the properties
       bound and the statements, prepared once (see -_writeRowForObject:). */
    NSMutableDictionary *_rowLayouts;

    /* The Z_ENT values of each entity and its subentities, as SQL ("3, 4"),
       by entity name (see -_onlyRowsOfEntity:column:). */
    NSMutableDictionary *_entityIDLists;

    /* Whether the R-tree of each R-tree fetch index is in the database,
       by its name (see -_rtreeConditionForPredicate:entity:). */
    NSMutableDictionary *_rtreeTables;
}

@end

/* For the coordinator's -destroyPersistentStoreAtURL:... and
   -replacePersistentStoreAtURL:...: a store's database emptied in its
   file, or made a copy of another's, through SQLite's backup (so that
   connections open to it stay good), and what is kept beside the file
   taken away or copied too. */
@interface NSSQLitePersistentStore (CDStoreFiles)
+ (BOOL)_destroyStoreAtURL:(NSURL *)url error:(NSError **)error;
+ (BOOL)_replaceStoreAtURL:(NSURL *)destination withStoreAtURL:(NSURL *)source error:(NSError **)error;
@end

/* The directory beside a SQLite store's file that holds what the store
   keeps outside it - .<name>_SUPPORT, as Apple names it.  It goes where
   the file goes. */
NSString *CDSQLiteSupportDirectoryForStoreURL(NSURL *url);
