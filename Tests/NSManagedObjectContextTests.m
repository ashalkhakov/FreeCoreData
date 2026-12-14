/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2006-2009 Christopher J. W. Lloyd <cjwl@objc.net> (Cocotron project)
   GNUstep port adaptations are released under the same MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
/* NSManagedObjectContextTests - basic context tests. */

#import <XCTest/XCTest.h>
#import <CoreData/CoreData.h>

@interface NSManagedObjectContextTests : XCTestCase

@property (nonatomic, strong) NSManagedObjectModel *model;
@property (nonatomic, strong) NSPersistentStoreCoordinator *psc;
@property (nonatomic, strong) NSManagedObjectContext *ctx;

@end

@implementation NSManagedObjectContextTests

- (void)setUp
{
    self.model = [[NSManagedObjectModel alloc] init];
    self.psc   = [[NSPersistentStoreCoordinator alloc]
                     initWithManagedObjectModel:self.model];
    NSError *err = nil;
    [self.psc addPersistentStoreWithType:NSInMemoryStoreType
                           configuration:nil URL:nil options:nil error:&err];
    self.ctx = [[NSManagedObjectContext alloc] init];
    [self.ctx setPersistentStoreCoordinator:self.psc];
}

- (void)tearDown
{
    self.ctx   = nil;
    self.psc   = nil;
    self.model = nil;
}

- (void)testContextCreation
{
    XCTAssertNotNil(self.ctx);
    XCTAssertNotNil([self.ctx persistentStoreCoordinator]);
    XCTAssertFalse([self.ctx hasChanges]);
}

- (void)testRegisteredObjects
{
    XCTAssertNotNil([self.ctx registeredObjects]);
    XCTAssertEqual([[self.ctx registeredObjects] count], (NSUInteger)0);
}

/* The context's sets come as snapshots, as Apple's do: what enumerates one
   may change the context meanwhile (a will-save observer that deletes what
   was inserted), and the snapshot is as it was. */
- (void)testItsSetsAreSnapshotsAChangeMeanwhileLeavesAlone
{
    NSEntityDescription *note = [[NSEntityDescription alloc] init];
    [note setName:@"Note"];
    NSAttributeDescription *title = [[NSAttributeDescription alloc] init];
    [title setName:@"title"];
    [title setAttributeType:NSStringAttributeType];
    [title setOptional:YES];
    [note setProperties:@[ title ]];
    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ note ]];
    NSPersistentStoreCoordinator *psc = [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    [psc addPersistentStoreWithType:NSInMemoryStoreType configuration:nil URL:nil options:nil error:NULL];
    NSManagedObjectContext *ctx = [[NSManagedObjectContext alloc] init];
    [ctx setPersistentStoreCoordinator:psc];

    for (int i = 0; i < 3; i++)
        [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:ctx];
    NSSet *inserted = [ctx insertedObjects];
    XCTAssertNoThrow({
        for (NSManagedObject *object in inserted) {
            [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:ctx];
            [ctx deleteObject:object];
            [ctx processPendingChanges];
        }
    }, @"enumerating the inserted objects while inserting, deleting and processing");
    XCTAssertEqual([inserted count], (NSUInteger)3, @"the snapshot as it was");
    XCTAssertEqual([[ctx insertedObjects] count], (NSUInteger)3, @"the context's now: the three inserted meanwhile");
    for (NSManagedObject *object in inserted) XCTAssertFalse([object isInserted]);

    NSSet *deleted = nil;
    NSManagedObject *gone = [[ctx insertedObjects] anyObject];
    [ctx save:NULL];
    [ctx deleteObject:gone];
    deleted = [ctx deletedObjects];
    XCTAssertTrue([gone isDeleted] && ![gone isInserted]);
    XCTAssertNoThrow({
        for (NSManagedObject *object in deleted)
            [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:ctx];
    }, @"enumerating the deleted objects while inserting");
}

- (void)testSaveWithNoChanges
{
    NSError *err = nil;
    BOOL ok = [self.ctx save:&err];
    XCTAssertTrue(ok);
    XCTAssertNil(err);
}

/* A context with a one entity model, used by the change notification
   tests below. */
- (NSManagedObjectContext *)contextWithNoteEntity
{
    NSAttributeDescription *text = [[NSAttributeDescription alloc] init];
    [text setName:@"text"];
    [text setAttributeType:NSStringAttributeType];
    [text setOptional:YES];

    NSEntityDescription *note = [[NSEntityDescription alloc] init];
    [note setName:@"Note"];
    [note setManagedObjectClassName:@"NSManagedObject"];
    [note setProperties:[NSArray arrayWithObject:text]];

    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:[NSArray arrayWithObject:note]];

    NSPersistentStoreCoordinator *psc =
        [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    NSError *err = nil;
    XCTAssertNotNil([psc addPersistentStoreWithType:NSInMemoryStoreType
                         configuration:nil URL:nil options:nil error:&err],
        @"unable to add the store: %@", err);

    NSManagedObjectContext *ctx = [[NSManagedObjectContext alloc] init];
    [ctx setPersistentStoreCoordinator:psc];

    /* The receiver keeps the whole stack alive for the test. */
    self.model = model;
    self.psc = psc;

    return ctx;
}

/* -reset tells its observers, before it returns, that every object it had
   is gone: the IDs of them all - temporary ones for objects never saved -
   under NSInvalidatedAllObjectsKey, and nothing of the changes still
   pending.  An empty context tells them too. */
- (void)testResetPostsTheIDsOfEveryObjectItHad
{
    NSManagedObjectContext *ctx = [self contextWithNoteEntity];
    NSMutableArray *notes = [NSMutableArray array];
    id observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSManagedObjectContextObjectsDidChangeNotification
        object:ctx queue:nil usingBlock:^(NSNotification *note) {
            [notes addObject:[note userInfo]];
        }];

    [ctx reset];
    XCTAssertEqual([notes count], (NSUInteger)1);
    XCTAssertEqualObjects([[notes lastObject] objectForKey:NSInvalidatedAllObjectsKey], @[]);

    NSManagedObject *saved = [NSEntityDescription insertNewObjectForEntityForName:@"Note"
                                                           inManagedObjectContext:ctx];
    [saved setValue:@"saved" forKey:@"text"];
    NSError *error = nil;
    XCTAssertTrue([ctx save:&error], @"%@", error);
    [ctx processPendingChanges];

    NSManagedObject *fetched = [[ctx executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Note"] error:NULL] firstObject];
    [fetched setValue:@"changed" forKey:@"text"];
    NSManagedObject *inserted = [NSEntityDescription insertNewObjectForEntityForName:@"Note"
                                                              inManagedObjectContext:ctx];
    NSSet *expected = [NSSet setWithObjects:[fetched objectID], [inserted objectID], nil];

    [notes removeAllObjects];
    [ctx reset];
    XCTAssertEqual([notes count], (NSUInteger)1);
    NSDictionary *userInfo = [notes lastObject];
    XCTAssertNil([userInfo objectForKey:NSInsertedObjectsKey]);
    XCTAssertNil([userInfo objectForKey:NSUpdatedObjectsKey]);
    NSArray *invalidated = [userInfo objectForKey:NSInvalidatedAllObjectsKey];
    XCTAssertTrue([invalidated isKindOfClass:[NSArray class]]);
    XCTAssertEqualObjects([NSSet setWithArray:invalidated], expected);
    XCTAssertEqual([[ctx registeredObjects] count], (NSUInteger)0);

    /* Nothing more comes once the changes it had would have been processed. */
    [ctx processPendingChanges];
    XCTAssertEqual([notes count], (NSUInteger)1);

    [[NSNotificationCenter defaultCenter] removeObserver:observer];
}

/* A rollback is told of, as on Apple: what was pending is posted first,
   as processing it would; then what the rollback undid - the objects it
   inserted and now has not as deleted, those it deleted and has again as
   inserted, those it changed and has as saved as updated. (Apple's posts
   the second twice.) An array controller showing the context's objects
   drops what was inserted on it. */
- (void)testRollbackPostsWhatItUndid
{
    NSManagedObjectContext *ctx = [self contextWithNoteEntity];
    NSManagedObject *kept = [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:ctx];
    [kept setValue:@"kept" forKey:@"text"];
    NSManagedObject *gone = [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:ctx];
    [gone setValue:@"gone" forKey:@"text"];
    NSError *error = nil;
    XCTAssertTrue([ctx save:&error], @"%@", error);
    [ctx processPendingChanges];

    [kept setValue:@"changed" forKey:@"text"];
    [ctx deleteObject:gone];
    NSManagedObject *fresh = [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:ctx];
    [fresh setValue:@"fresh" forKey:@"text"];

    NSMutableArray *notes = [NSMutableArray array];
    id observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSManagedObjectContextObjectsDidChangeNotification
        object:ctx queue:nil usingBlock:^(NSNotification *note) {
            [notes addObject:[note userInfo]];
        }];
    [ctx rollback];
    [[NSNotificationCenter defaultCenter] removeObserver:observer];

    XCTAssertGreaterThanOrEqual([notes count], (NSUInteger)2);
    if ([notes count] < 2) return;
    NSDictionary *pending = [notes firstObject];
    XCTAssertEqualObjects([pending objectForKey:NSInsertedObjectsKey], [NSSet setWithObject:fresh]);
    XCTAssertEqualObjects([pending objectForKey:NSDeletedObjectsKey], [NSSet setWithObject:gone]);
    XCTAssertEqualObjects([pending objectForKey:NSUpdatedObjectsKey], [NSSet setWithObject:kept]);
    NSDictionary *undone = [notes objectAtIndex:1];
    XCTAssertEqualObjects([undone objectForKey:NSDeletedObjectsKey], [NSSet setWithObject:fresh]);
    XCTAssertEqualObjects([undone objectForKey:NSInsertedObjectsKey], [NSSet setWithObject:gone]);
    XCTAssertEqualObjects([undone objectForKey:NSUpdatedObjectsKey], [NSSet setWithObject:kept]);
    XCTAssertEqualObjects([kept valueForKey:@"text"], @"kept");
    XCTAssertFalse([ctx hasChanges]);
    XCTAssertFalse([[ctx registeredObjects] containsObject:fresh]);

    /* Nothing more at the end of the event; a rollback of nothing posts nothing. */
    [notes removeAllObjects];
    observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSManagedObjectContextObjectsDidChangeNotification
        object:ctx queue:nil usingBlock:^(NSNotification *note) {
            [notes addObject:[note userInfo]];
        }];
    [ctx processPendingChanges];
    [ctx rollback];
    XCTAssertEqual([notes count], (NSUInteger)0, @"%@", notes);
    [[NSNotificationCenter defaultCenter] removeObserver:observer];
}

/* An object changed, then deleted: a rollback tells of it as inserted
   again, not as updated too, as on Apple. */
- (void)testRollbackOfAChangedObjectDeletedTellsOfItAsInserted
{
    NSManagedObjectContext *ctx = [self contextWithNoteEntity];
    NSManagedObject *note = [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:ctx];
    [note setValue:@"saved" forKey:@"text"];
    NSError *error = nil;
    XCTAssertTrue([ctx save:&error], @"%@", error);
    [ctx processPendingChanges];
    [note setValue:@"changed" forKey:@"text"];
    [ctx processPendingChanges];
    [ctx deleteObject:note];

    NSMutableArray *notes = [NSMutableArray array];
    id observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSManagedObjectContextObjectsDidChangeNotification
        object:ctx queue:nil usingBlock:^(NSNotification *n) {
            [notes addObject:[n userInfo]];
        }];
    [ctx rollback];
    [[NSNotificationCenter defaultCenter] removeObserver:observer];

    XCTAssertGreaterThanOrEqual([notes count], (NSUInteger)2);
    if ([notes count] < 2) return;
    XCTAssertEqualObjects([[notes firstObject] objectForKey:NSDeletedObjectsKey], [NSSet setWithObject:note]);
    NSDictionary *undone = [notes objectAtIndex:1];
    XCTAssertEqualObjects([undone objectForKey:NSInsertedObjectsKey], [NSSet setWithObject:note]);
    XCTAssertEqual([[undone objectForKey:NSUpdatedObjectsKey] count], (NSUInteger)0, @"%@", undone);
    XCTAssertEqual([[undone objectForKey:NSDeletedObjectsKey] count], (NSUInteger)0, @"%@", undone);
    XCTAssertEqualObjects([note valueForKey:@"text"], @"saved");
}

/* A merge is told of at once, as on Apple: one objects-did-change
   notification posted before the merge returns, with the merge's
   insertions, deletions and refreshes and whatever the context had
   pending of its own - an object edited here and refreshed by the merge
   is both updated and refreshed.  Nothing is left for the event's end.
   The same for a merge of a save's object IDs into several contexts. */
- (void)testAMergeIsToldOfAtOnce
{
    for (NSString *how in @[ @"notification", @"remote" ]) {
        NSManagedObjectContext *saving = [self contextWithNoteEntity];
        NSManagedObjectContext *merging = [[NSManagedObjectContext alloc] init];
        [merging setPersistentStoreCoordinator:[saving persistentStoreCoordinator]];

        NSManagedObject *edited = [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:saving];
        NSManagedObject *gone = [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:saving];
        [edited setValue:@"edited" forKey:@"text"];
        [gone setValue:@"gone" forKey:@"text"];
        NSError *error = nil;
        XCTAssertTrue([saving save:&error], @"%@", error);

        NSManagedObject *mergingEdited = [merging existingObjectWithID:[edited objectID] error:NULL];
        NSManagedObject *mergingGone = [merging existingObjectWithID:[gone objectID] error:NULL];
        [merging processPendingChanges];

        NSMutableArray *notes = [NSMutableArray array];
        id observer = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSManagedObjectContextObjectsDidChangeNotification
            object:merging queue:nil usingBlock:^(NSNotification *note) {
                [notes addObject:[note userInfo]];
            }];

        NSManagedObject *local = [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:merging];
        [local setValue:@"local" forKey:@"text"];
        [mergingEdited setValue:@"edited here" forKey:@"text"];

        NSManagedObject *added = [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:saving];
        [added setValue:@"added" forKey:@"text"];
        [edited setValue:@"edited there" forKey:@"text"];
        [saving deleteObject:gone];
        __block NSDictionary *saved = nil;
        id saveObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSManagedObjectContextDidSaveNotification
            object:saving queue:nil usingBlock:^(NSNotification *note) {
                saved = [note userInfo];
            }];
        XCTAssertTrue([saving save:&error], @"%@", error);
        [[NSNotificationCenter defaultCenter] removeObserver:saveObserver];

        if ([how isEqualToString:@"notification"])
            [merging mergeChangesFromContextDidSaveNotification:
                [NSNotification notificationWithName:NSManagedObjectContextDidSaveNotification object:saving userInfo:saved]];
        else {
            NSMutableDictionary *ids = [NSMutableDictionary dictionary];
            for (NSString *key in @[ NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey ])
                ids[key] = [[saved[key] allObjects] valueForKey:@"objectID"];
            [NSManagedObjectContext mergeChangesFromRemoteContextSave:ids intoContexts:@[ merging ]];
        }

        XCTAssertEqual([notes count], (NSUInteger)1, @"%@: told before the merge returns", how);
        NSDictionary *userInfo = [notes lastObject];
        NSSet *inserted = userInfo[NSInsertedObjectsKey];
        XCTAssertEqual([inserted count], (NSUInteger)2, @"%@", how);
        XCTAssertTrue([inserted containsObject:local], @"%@", how);
        XCTAssertTrue([userInfo[NSUpdatedObjectsKey] containsObject:mergingEdited], @"%@", how);
        XCTAssertTrue([userInfo[NSRefreshedObjectsKey] containsObject:mergingEdited], @"%@", how);
        XCTAssertTrue([userInfo[NSDeletedObjectsKey] containsObject:mergingGone], @"%@", how);

        [merging processPendingChanges];
        XCTAssertEqual([notes count], (NSUInteger)1, @"%@: nothing left for the event's end", how);
        [[NSNotificationCenter defaultCenter] removeObserver:observer];
    }
}

- (void)testProcessPendingChangesPostsObjectsDidChangeNotification
{
    NSManagedObjectContext *ctx = [self contextWithNoteEntity];
    __block NSDictionary *userInfo = nil;
    id observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSManagedObjectContextObjectsDidChangeNotification
        object:ctx queue:nil usingBlock:^(NSNotification *note) {
            userInfo = [note userInfo];
        }];

    NSManagedObject *inserted =
        [NSEntityDescription insertNewObjectForEntityForName:@"Note"
                             inManagedObjectContext:ctx];
    [inserted setValue:@"hello" forKey:@"text"];

    [ctx processPendingChanges];

    XCTAssertNotNil(userInfo);
    XCTAssertTrue([[userInfo objectForKey:NSInsertedObjectsKey] containsObject:inserted]);

    /* Changes are reported only once. */
    userInfo = nil;
    [ctx processPendingChanges];
    XCTAssertNil(userInfo);

    /* Updating a registered object reports it as updated. */
    [inserted setValue:@"goodbye" forKey:@"text"];
    [ctx processPendingChanges];
    XCTAssertNotNil(userInfo);
    XCTAssertTrue([[userInfo objectForKey:NSUpdatedObjectsKey] containsObject:inserted]);

    /* Deleting it reports it as deleted. */
    userInfo = nil;
    [ctx deleteObject:inserted];
    [ctx processPendingChanges];
    XCTAssertNotNil(userInfo);
    XCTAssertTrue([[userInfo objectForKey:NSDeletedObjectsKey] containsObject:inserted]);

    [[NSNotificationCenter defaultCenter] removeObserver:observer];
}

/* Category <-> products (one-to-many), person <-> partner (one-to-one). */
static NSManagedObjectContext *InverseTestContext(void)
{
    NSEntityDescription *category = [[NSEntityDescription alloc] init];
    [category setName:@"InverseCategory"];
    [category setManagedObjectClassName:@"NSManagedObject"];
    NSEntityDescription *product = [[NSEntityDescription alloc] init];
    [product setName:@"InverseProduct"];
    [product setManagedObjectClassName:@"NSManagedObject"];
    NSEntityDescription *person = [[NSEntityDescription alloc] init];
    [person setName:@"InversePerson"];
    [person setManagedObjectClassName:@"NSManagedObject"];
    NSMutableArray *names = [NSMutableArray array];
    for (int i = 0; i < 3; i++) {
        NSAttributeDescription *name = [[NSAttributeDescription alloc] init];
        [name setName:@"name"];
        [name setAttributeType:NSStringAttributeType];
        [name setOptional:YES];
        [names addObject:name];
    }
    NSRelationshipDescription *products = [[NSRelationshipDescription alloc] init];
    [products setName:@"products"];
    [products setDestinationEntity:product];
    [products setMaxCount:0];
    [products setOptional:YES];
    NSRelationshipDescription *owner = [[NSRelationshipDescription alloc] init];
    [owner setName:@"category"];
    [owner setDestinationEntity:category];
    [owner setMaxCount:1];
    [owner setOptional:YES];
    [products setInverseRelationship:owner];
    [owner setInverseRelationship:products];
    NSRelationshipDescription *partner = [[NSRelationshipDescription alloc] init];
    [partner setName:@"partner"];
    [partner setDestinationEntity:person];
    [partner setMaxCount:1];
    [partner setOptional:YES];
    [partner setInverseRelationship:partner];
    [category setProperties:@[ names[0], products ]];
    [product setProperties:@[ names[1], owner ]];
    [person setProperties:@[ names[2], partner ]];
    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ category, product, person ]];
    NSPersistentStoreCoordinator *psc = [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    [psc addPersistentStoreWithType:NSInMemoryStoreType configuration:nil URL:nil options:nil error:NULL];
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSMainQueueConcurrencyType];
    [context setPersistentStoreCoordinator:psc];
    return context;
}

static NSManagedObject *InverseTestObject(NSManagedObjectContext *context, NSString *entity, NSString *name)
{
    NSManagedObject *object = [NSEntityDescription insertNewObjectForEntityForName:entity inManagedObjectContext:context];
    [object setValue:name forKey:@"name"];
    return object;
}

static NSArray *InverseTestNames(id objects)
{
    return [[[objects valueForKey:@"name"] allObjects] sortedArrayUsingSelector:@selector(compare:)];
}

/* A to-many of an object just made is an empty set, not nil, as on
   Apple, and reading it is no change. */
- (void)testANewObjectsToManyIsEmpty
{
    NSManagedObjectContext *context = InverseTestContext();
    NSManagedObject *category = InverseTestObject(context, @"InverseCategory", @"C");
    [context processPendingChanges];

    id products = [category valueForKey:@"products"];
    XCTAssertNotNil(products);
    XCTAssertTrue([products isKindOfClass:[NSSet class]]);
    XCTAssertEqual([products count], (NSUInteger)0);
    XCTAssertEqualObjects([products setByAddingObject:@"x"], [NSSet setWithObject:@"x"]);
    XCTAssertNotNil([category primitiveValueForKey:@"products"]);
    XCTAssertNil([[category changedValues] objectForKey:@"products"]);

    NSManagedObject *loose = [[NSManagedObject alloc]
        initWithEntity:[category entity] insertIntoManagedObjectContext:nil];
    XCTAssertEqual([[loose valueForKey:@"products"] count], (NSUInteger)0);
    XCTAssertNotNil([loose valueForKey:@"products"], @"one in no context too");
}

- (void)testAnObjectAddedToAToManyLeavesItsOldOwner
{
    /* Apple: a product added to a category's products, by setting the set
       or through -mutableSetValueForKey:, is no longer among the products
       of the category it had, before a save and after it. */
    for (NSString *how in @[ @"set", @"mutable" ]) {
        NSManagedObjectContext *context = InverseTestContext();
        NSManagedObject *drinks = InverseTestObject(context, @"InverseCategory", @"drinks");
        NSManagedObject *sauces = InverseTestObject(context, @"InverseCategory", @"sauces");
        NSManagedObject *chai = InverseTestObject(context, @"InverseProduct", @"chai");
        NSManagedObject *syrup = InverseTestObject(context, @"InverseProduct", @"syrup");
        [chai setValue:drinks forKey:@"category"];
        [syrup setValue:sauces forKey:@"category"];
        NSError *error = nil;
        XCTAssertTrue([context save:&error], @"%@", error);

        if ([how isEqualToString:@"set"])
            [drinks setValue:[NSSet setWithObjects:chai, syrup, nil] forKey:@"products"];
        else
            [[drinks mutableSetValueForKey:@"products"] addObject:syrup];
        XCTAssertEqualObjects([syrup valueForKey:@"category"], drinks, @"%@", how);
        XCTAssertEqualObjects(InverseTestNames([sauces valueForKey:@"products"]), @[], @"%@", how);
        XCTAssertTrue([[context updatedObjects] containsObject:sauces], @"%@: the old owner changed", how);

        XCTAssertTrue([context save:&error], @"%@", error);
        [context reset];
        NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:@"InverseCategory"];
        [request setPredicate:[NSPredicate predicateWithFormat:@"name == 'sauces'"]];
        NSManagedObject *saved = [[context executeFetchRequest:request error:NULL] firstObject];
        XCTAssertEqualObjects(InverseTestNames([saved valueForKey:@"products"]), @[], @"%@: after a save", how);
    }
}

- (void)testAToOneSetToWhatItIsChangesNothingOfItsOwner
{
    /* Apple: a product's category set to the category it has (as a pop-up
       sets what it shows) adds nothing to the category's products; saved,
       the category has nothing changed, so read again keeping its changes
       (as after another context's save) it has what that context added.
       The check for "already there" must not leave a pending copy of the
       products behind, which no save clears and every refresh keeps. */
    NSManagedObjectContext *context = InverseTestContext();
    NSManagedObject *drinks = InverseTestObject(context, @"InverseCategory", @"drinks");
    NSManagedObject *chai = InverseTestObject(context, @"InverseProduct", @"chai");
    [chai setValue:drinks forKey:@"category"];
    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"%@", error);
    XCTAssertEqualObjects(InverseTestNames([drinks valueForKey:@"products"]), @[ @"chai" ]);

    [chai setValue:drinks forKey:@"category"];
    XCTAssertTrue([context save:&error], @"%@", error);
    XCTAssertFalse([drinks hasChanges], @"the category left changed: %@", [drinks changedValues]);
    XCTAssertEqual([[drinks changedValues] count], (NSUInteger)0);

    NSManagedObjectContext *other = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSMainQueueConcurrencyType];
    [other setPersistentStoreCoordinator:[context persistentStoreCoordinator]];
    NSManagedObject *drinksThere = [other existingObjectWithID:[drinks objectID] error:&error];
    NSManagedObject *tea = InverseTestObject(other, @"InverseProduct", @"tea");
    [tea setValue:drinksThere forKey:@"category"];
    XCTAssertTrue([other save:&error], @"%@", error);

    [context refreshObject:drinks mergeChanges:YES];
    XCTAssertEqualObjects(InverseTestNames([drinks valueForKey:@"products"]), (@[ @"chai", @"tea" ]),
                          @"read again: what the other context added");
}

- (void)testAOneToOnePartnersOldPartnerHasNone
{
    NSManagedObjectContext *context = InverseTestContext();
    NSManagedObject *ann = InverseTestObject(context, @"InversePerson", @"ann");
    NSManagedObject *bob = InverseTestObject(context, @"InversePerson", @"bob");
    NSManagedObject *cy = InverseTestObject(context, @"InversePerson", @"cy");
    [ann setValue:bob forKey:@"partner"];
    [cy setValue:bob forKey:@"partner"];
    XCTAssertEqualObjects([bob valueForKey:@"partner"], cy);
    XCTAssertNil([ann valueForKey:@"partner"]);
}

/* Every string constant has the value Apple's Core Data gives it (as
   printed on macOS 15), not its own name: code that matches a notification
   or a key by string, such as gnustep-gui's controllers, which cannot link
   Core Data, then works with both. */
/* A SQLite store of count items (name "item <i>"), and a context on it with
   nothing registered. */
static NSManagedObjectContext *RegistrationTestContext(NSUInteger count)
{
    NSEntityDescription *item = [[NSEntityDescription alloc] init];
    [item setName:@"RegisteredItem"];
    [item setManagedObjectClassName:@"NSManagedObject"];
    NSAttributeDescription *name = [[NSAttributeDescription alloc] init];
    [name setName:@"name"];
    [name setAttributeType:NSStringAttributeType];
    [name setOptional:YES];
    [item setProperties:@[ name ]];
    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ item ]];
    NSPersistentStoreCoordinator *psc = [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"registration-%@.sqlite", [[NSUUID UUID] UUIDString]]];
    NSError *error = nil;
    if ([psc addPersistentStoreWithType:NSSQLiteStoreType configuration:nil
                                    URL:[NSURL fileURLWithPath:path] options:nil error:&error] == nil)
        return nil;
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSMainQueueConcurrencyType];
    [context setPersistentStoreCoordinator:psc];
    @autoreleasepool {
        for (NSUInteger i = 0; i < count; i++)
            [[NSEntityDescription insertNewObjectForEntityForName:@"RegisteredItem" inManagedObjectContext:context]
                setValue:[NSString stringWithFormat:@"item %lu", (unsigned long)i] forKey:@"name"];
        [context save:NULL];
        [context reset];
    }
    return context;
}

static NSArray *RegistrationTestFetch(NSManagedObjectContext *context)
{
    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:@"RegisteredItem"];
    [request setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]];
    return [context executeFetchRequest:request error:NULL];
}

/* As Apple's: a context keeps the objects it has changes of, and lets go
   of the others when nothing else holds them - with their rows. */
- (void)testAnUnchangedObjectLetGoIsNoLongerRegistered
{
    NSManagedObjectContext *context = RegistrationTestContext(10);
    XCTAssertNotNil(context);
    NSManagedObjectID *unchangedID = nil, *changedID = nil;
    @autoreleasepool {
        NSArray *items = RegistrationTestFetch(context);
        for (NSManagedObject *item in items) [item valueForKey:@"name"];
        XCTAssertEqual([[context registeredObjects] count], (NSUInteger)10);
        unchangedID = [items[0] objectID];
        changedID = [items[1] objectID];
        [items[1] setValue:@"changed" forKey:@"name"];
    }
    XCTAssertEqual([[context registeredObjects] count], (NSUInteger)1, @"the changed one only");
    XCTAssertNil([context objectRegisteredForID:unchangedID]);
    NSManagedObject *changed = [context objectRegisteredForID:changedID];
    XCTAssertEqualObjects([changed valueForKey:@"name"], @"changed");
    XCTAssertTrue([changed hasChanges]);
}

/* One let go is made again when asked for, with its values. */
- (void)testAnObjectLetGoIsReadAgain
{
    NSManagedObjectContext *context = RegistrationTestContext(3);
    NSManagedObjectID *objectID = nil;
    @autoreleasepool {
        NSManagedObject *item = RegistrationTestFetch(context)[2];
        XCTAssertEqualObjects([item valueForKey:@"name"], @"item 2");
        objectID = [item objectID];
    }
    XCTAssertNil([context objectRegisteredForID:objectID]);
    NSManagedObject *again = [context objectWithID:objectID];
    XCTAssertEqualObjects([again valueForKey:@"name"], @"item 2");
    XCTAssertEqual([context objectRegisteredForID:objectID], again);
    XCTAssertEqual([RegistrationTestFetch(context) objectAtIndex:2], again, @"a fetch finds the one registered");
}

- (void)testAContextRetainingItsObjectsKeepsThemRegistered
{
    NSManagedObjectContext *context = RegistrationTestContext(5);
    [context setRetainsRegisteredObjects:YES];
    XCTAssertTrue([context retainsRegisteredObjects]);
    @autoreleasepool {
        RegistrationTestFetch(context);
    }
    XCTAssertEqual([[context registeredObjects] count], (NSUInteger)5);
}

- (void)testItsRetainPolicyCannotChangeWhileObjectsAreRegistered
{
    NSManagedObjectContext *context = RegistrationTestContext(2);
    NSArray *items = RegistrationTestFetch(context);
    XCTAssertThrowsSpecificNamed([context setRetainsRegisteredObjects:YES], NSException,
                                 NSInternalInconsistencyException);
    XCTAssertFalse([context retainsRegisteredObjects]);
    items = nil;
    [context reset];
    XCTAssertNoThrow([context setRetainsRegisteredObjects:YES]);
}

/* A deletion saved leaves its object unregistered, with no context, even
   held; an insertion saved and let go is let go of. */
- (void)testWhatASaveDeletedOrInsertedIsNotKept
{
    NSManagedObjectContext *context = RegistrationTestContext(3);
    NSManagedObject *deleted = nil;
    NSManagedObjectID *insertedID = nil;
    @autoreleasepool {
        deleted = RegistrationTestFetch(context)[0];
        [context deleteObject:deleted];
        NSManagedObject *inserted = [NSEntityDescription insertNewObjectForEntityForName:@"RegisteredItem"
                                                                  inManagedObjectContext:context];
        [inserted setValue:@"new" forKey:@"name"];
        NSError *error = nil;
        XCTAssertTrue([context save:&error], @"%@", error);
        insertedID = [inserted objectID];
    }
    XCTAssertFalse([[context registeredObjects] containsObject:deleted]);
    XCTAssertNil([deleted managedObjectContext]);
    XCTAssertNil([context objectRegisteredForID:insertedID]);
    XCTAssertEqual([[context registeredObjects] count], (NSUInteger)0);
}

- (void)testAnObjectARollbackRevertedIsLetGo
{
    NSManagedObjectContext *context = RegistrationTestContext(3);
    NSManagedObjectID *revertedID = nil;
    @autoreleasepool {
        NSManagedObject *item = RegistrationTestFetch(context)[0];
        [item setValue:@"changed" forKey:@"name"];
        revertedID = [item objectID];
        [context rollback];
    }
    XCTAssertNil([context objectRegisteredForID:revertedID]);
    XCTAssertEqual([[context registeredObjects] count], (NSUInteger)0);
    XCTAssertEqualObjects([[context objectWithID:revertedID] valueForKey:@"name"], @"item 0");
}

/* What a save deleted it lets go of, and does not tell of again: no
   objects-did-change notification follows the save, as on Apple.  (An
   observer that takes updated objects in was handed the deleted ones,
   with no context.) */
- (void)testASavesDeletionsAreNotToldOfAfterwardsAsUpdated
{
    NSEntityDescription *folder = [[NSEntityDescription alloc] init];
    [folder setName:@"Folder"];
    [folder setManagedObjectClassName:@"NSManagedObject"];
    NSEntityDescription *note = [[NSEntityDescription alloc] init];
    [note setName:@"Note"];
    [note setManagedObjectClassName:@"NSManagedObject"];
    NSAttributeDescription *folderName = [[NSAttributeDescription alloc] init];
    [folderName setName:@"name"];
    [folderName setAttributeType:NSStringAttributeType];
    [folderName setOptional:YES];
    NSAttributeDescription *noteName = [folderName copy];
    NSRelationshipDescription *notes = [[NSRelationshipDescription alloc] init];
    [notes setName:@"notes"];
    [notes setDestinationEntity:note];
    [notes setMaxCount:0];
    [notes setOptional:YES];
    [notes setDeleteRule:NSCascadeDeleteRule];
    NSRelationshipDescription *inFolder = [[NSRelationshipDescription alloc] init];
    [inFolder setName:@"folder"];
    [inFolder setDestinationEntity:folder];
    [inFolder setMaxCount:1];
    [inFolder setOptional:YES];
    [inFolder setDeleteRule:NSNullifyDeleteRule];
    [notes setInverseRelationship:inFolder];
    [inFolder setInverseRelationship:notes];
    [folder setProperties:@[ folderName, notes ]];
    [note setProperties:@[ noteName, inFolder ]];
    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ folder, note ]];
    NSPersistentStoreCoordinator *psc = [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    [psc addPersistentStoreWithType:NSInMemoryStoreType configuration:nil URL:nil options:nil error:NULL];
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSMainQueueConcurrencyType];
    [context setPersistentStoreCoordinator:psc];

    NSManagedObject *f = [NSEntityDescription insertNewObjectForEntityForName:@"Folder" inManagedObjectContext:context];
    [f setValue:@"F" forKey:@"name"];
    NSManagedObject *n = [NSEntityDescription insertNewObjectForEntityForName:@"Note" inManagedObjectContext:context];
    [n setValue:@"N" forKey:@"name"];
    [n setValue:f forKey:@"folder"];
    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"%@", error);

    [context deleteObject:f];
    [context processPendingChanges];

    NSMutableArray *posted = [NSMutableArray array];
    id observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSManagedObjectContextObjectsDidChangeNotification
                    object:context
                     queue:nil
                usingBlock:^(NSNotification *notification) {
        [posted addObject:[notification userInfo]];
    }];

    XCTAssertTrue([context save:&error], @"%@", error);
    XCTAssertNil([f managedObjectContext]);
    XCTAssertNil([n managedObjectContext]);
    [context processPendingChanges];

    XCTAssertEqual([posted count], (NSUInteger)0, @"%@", posted);
    XCTAssertEqual([[context updatedObjects] count], (NSUInteger)0);
    XCTAssertFalse([context hasChanges]);
    [[NSNotificationCenter defaultCenter] removeObserver:observer];
}

- (void)testStringConstantsHaveCoreDataValues
{
    NSDictionary *expected = @{
        @"NSAddedPersistentStoresKey": @"added",
        @"NSAffectedStoresErrorKey": @"NSAffectedStoresErrorKey",
        @"NSDeletedObjectIDsKey": @"deleted_objectIDs",
        @"NSDeletedObjectsKey": @"deleted",
        @"NSDetailedErrorsKey": @"NSDetailedErrors",
        @"NSIgnorePersistentStoreVersioningOption": @"NSIgnorePersistentStoreVersioningOption",
        @"NSInMemoryStoreType": @"InMemory",
        @"NSInferMappingModelAutomaticallyOption": @"NSInferMappingModelAutomaticallyOption",
        @"NSInsertedObjectIDsKey": @"inserted_objectIDs",
        @"NSInsertedObjectsKey": @"inserted",
        @"NSInvalidatedAllObjectsKey": @"invalidatedAll",
        @"NSInvalidatedObjectsKey": @"invalidated",
        @"NSManagedObjectContextDidSaveNotification": @"NSManagingContextDidSaveChangesNotification",
        @"NSManagedObjectContextDidSaveObjectIDsNotification": @"NSManagedObjectContextDidSaveObjectIDsNotification",
        @"NSManagedObjectContextObjectsDidChangeNotification": @"NSObjectsChangedInManagingContextNotification",
        @"NSManagedObjectContextWillSaveNotification": @"NSManagingContextWillSaveChangesNotification",
        @"NSMigratePersistentStoresAutomaticallyOption": @"NSMigratePersistentStoresAutomaticallyOption",
        @"NSMigrationDestinationObjectKey": @"destination",
        @"NSMigrationEntityMappingKey": @"entityMapping",
        @"NSMigrationEntityPolicyKey": @"entityPolicy",
        @"NSMigrationManagerKey": @"manager",
        @"NSMigrationPropertyMappingKey": @"propertyMapping",
        @"NSMigrationSourceObjectKey": @"source",
        @"NSPersistentHistoryTokenKey": @"historyToken",
        @"NSPersistentHistoryTrackingKey": @"NSPersistentHistoryTrackingKey",
        @"NSPersistentStoreCoordinatorStoresDidChangeNotification": @"NSPersistentStoreCoordinatorStoresDidChangeNotification",
        @"NSPersistentStoreRemoteChangeNotification": @"NSPersistentStoreRemoteChangeNotification",
        @"NSPersistentStoreRemoteChangeNotificationPostOptionKey": @"NSPersistentStoreRemoteChangeNotificationOptionKey",
        @"NSPersistentStoreSaveConflictsErrorKey": @"conflictList",
        @"NSReadOnlyPersistentStoreOption": @"NSReadOnlyPersistentStoreOption",
        @"NSRefreshedObjectsKey": @"refreshed",
        @"NSRemovedPersistentStoresKey": @"removed",
        @"NSSQLiteErrorDomain": @"NSSQLiteErrorDomain",
        @"NSSQLiteManualVacuumOption": @"NSSQLiteManualVacuumOption",
        @"NSSQLiteStoreType": @"SQLite",
        @"NSStoreModelVersionHashesKey": @"NSStoreModelVersionHashes",
        @"NSStoreModelVersionIdentifiersKey": @"NSStoreModelVersionIdentifiers",
        @"NSStoreTypeKey": @"NSStoreType",
        @"NSStoreUUIDKey": @"NSStoreUUID",
        @"NSUUIDChangedPersistentStoresKey": @"changedUUID",
        @"NSUpdatedObjectIDsKey": @"updated_objectIDs",
        @"NSUpdatedObjectsKey": @"updated",
        @"NSValidationKeyErrorKey": @"NSValidationErrorKey",
        @"NSValidationObjectErrorKey": @"NSValidationErrorObject",
        @"NSValidationPredicateErrorKey": @"NSValidationErrorPredicate",
        @"NSValidationValueErrorKey": @"NSValidationErrorValue",
        @"NSXMLStoreType": @"XML",
    };
    NSDictionary *actual = @{
        @"NSAddedPersistentStoresKey": NSAddedPersistentStoresKey,
        @"NSAffectedStoresErrorKey": NSAffectedStoresErrorKey,
        @"NSDeletedObjectIDsKey": NSDeletedObjectIDsKey,
        @"NSDeletedObjectsKey": NSDeletedObjectsKey,
        @"NSDetailedErrorsKey": NSDetailedErrorsKey,
        @"NSIgnorePersistentStoreVersioningOption": NSIgnorePersistentStoreVersioningOption,
        @"NSInMemoryStoreType": NSInMemoryStoreType,
        @"NSInferMappingModelAutomaticallyOption": NSInferMappingModelAutomaticallyOption,
        @"NSInsertedObjectIDsKey": NSInsertedObjectIDsKey,
        @"NSInsertedObjectsKey": NSInsertedObjectsKey,
        @"NSInvalidatedAllObjectsKey": NSInvalidatedAllObjectsKey,
        @"NSInvalidatedObjectsKey": NSInvalidatedObjectsKey,
        @"NSManagedObjectContextDidSaveNotification": NSManagedObjectContextDidSaveNotification,
        @"NSManagedObjectContextDidSaveObjectIDsNotification": NSManagedObjectContextDidSaveObjectIDsNotification,
        @"NSManagedObjectContextObjectsDidChangeNotification": NSManagedObjectContextObjectsDidChangeNotification,
        @"NSManagedObjectContextWillSaveNotification": NSManagedObjectContextWillSaveNotification,
        @"NSMigratePersistentStoresAutomaticallyOption": NSMigratePersistentStoresAutomaticallyOption,
        @"NSMigrationDestinationObjectKey": NSMigrationDestinationObjectKey,
        @"NSMigrationEntityMappingKey": NSMigrationEntityMappingKey,
        @"NSMigrationEntityPolicyKey": NSMigrationEntityPolicyKey,
        @"NSMigrationManagerKey": NSMigrationManagerKey,
        @"NSMigrationPropertyMappingKey": NSMigrationPropertyMappingKey,
        @"NSMigrationSourceObjectKey": NSMigrationSourceObjectKey,
        @"NSPersistentHistoryTokenKey": NSPersistentHistoryTokenKey,
        @"NSPersistentHistoryTrackingKey": NSPersistentHistoryTrackingKey,
        @"NSPersistentStoreCoordinatorStoresDidChangeNotification": NSPersistentStoreCoordinatorStoresDidChangeNotification,
        @"NSPersistentStoreRemoteChangeNotification": NSPersistentStoreRemoteChangeNotification,
        @"NSPersistentStoreRemoteChangeNotificationPostOptionKey": NSPersistentStoreRemoteChangeNotificationPostOptionKey,
        @"NSPersistentStoreSaveConflictsErrorKey": NSPersistentStoreSaveConflictsErrorKey,
        @"NSReadOnlyPersistentStoreOption": NSReadOnlyPersistentStoreOption,
        @"NSRefreshedObjectsKey": NSRefreshedObjectsKey,
        @"NSRemovedPersistentStoresKey": NSRemovedPersistentStoresKey,
        @"NSSQLiteErrorDomain": NSSQLiteErrorDomain,
        @"NSSQLiteManualVacuumOption": NSSQLiteManualVacuumOption,
        @"NSSQLiteStoreType": NSSQLiteStoreType,
        @"NSStoreModelVersionHashesKey": NSStoreModelVersionHashesKey,
        @"NSStoreModelVersionIdentifiersKey": NSStoreModelVersionIdentifiersKey,
        @"NSStoreTypeKey": NSStoreTypeKey,
        @"NSStoreUUIDKey": NSStoreUUIDKey,
        @"NSUUIDChangedPersistentStoresKey": NSUUIDChangedPersistentStoresKey,
        @"NSUpdatedObjectIDsKey": NSUpdatedObjectIDsKey,
        @"NSUpdatedObjectsKey": NSUpdatedObjectsKey,
        @"NSValidationKeyErrorKey": NSValidationKeyErrorKey,
        @"NSValidationObjectErrorKey": NSValidationObjectErrorKey,
        @"NSValidationPredicateErrorKey": NSValidationPredicateErrorKey,
        @"NSValidationValueErrorKey": NSValidationValueErrorKey,
        @"NSXMLStoreType": NSXMLStoreType,
    };
    for (NSString *name in expected)
        XCTAssertEqualObjects([actual objectForKey:name],
                              [expected objectForKey:name], @"%@", name);
}

@end
