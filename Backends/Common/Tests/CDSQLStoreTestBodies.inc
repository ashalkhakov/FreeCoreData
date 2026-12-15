/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */

/* The tests every SQL backend runs, included into each backend's suite.

   This file is not compiled on its own: each backend's test class
   #includes it inside its own @implementation, after the handful of
   methods that say which store to open and how to drop its connection (see
   CDSQLStoreTestCase.h for why they are included rather than inherited).
   It therefore contains method bodies and file-static helpers and nothing
   else - no @implementation, no @end.

   Anything specific to one server belongs in that backend's suite, not
   here.  A test that cannot be written against both - MySQL's session
   locks, PostgreSQL's schemas as such - is a test for the backend's own
   file. */

/* -- store setup ------------------------------------------------------ */

- (void)testStoreCreatesItsSchemaAndStampsMetadata
{
    if (![self databaseAvailable]) return;

    NSPersistentStore *store = [[[self.context persistentStoreCoordinator] persistentStores] firstObject];
    NSDictionary *metadata = [store metadata];

    XCTAssertEqualObjects([metadata objectForKey:NSStoreTypeKey], [self storeType]);
    XCTAssertNotNil([metadata objectForKey:NSStoreUUIDKey]);

    NSDictionary *hashes = [metadata objectForKey:NSStoreModelVersionHashesKey];

    XCTAssertNotNil([hashes objectForKey:@"Person"]);
    XCTAssertNotNil([hashes objectForKey:@"Company"]);
}

- (void)testMetadataSurvivesReopening
{
    if (![self databaseAvailable]) return;

    NSString *uuid = [[[[[self.context persistentStoreCoordinator] persistentStores] firstObject] metadata]
                         objectForKey:NSStoreUUIDKey];

    NSManagedObjectContext *reopened = [self newContext];
    NSString *reopenedUUID = [[[[[reopened persistentStoreCoordinator] persistentStores] firstObject] metadata]
                                 objectForKey:NSStoreUUIDKey];

    XCTAssertEqualObjects(uuid, reopenedUUID);
}

/* A URL names a database, and the store inside it is named by the options,
   so reading or writing a store's metadata by URL needs them: without them
   the answer is about whatever the connection's default schema holds -
   another store, or nothing at all.  Asked WITH them, the store class
   answers for the store that was asked about. */
- (void)testMetadataByURLNeedsTheStoresOptions
{
    if (![self databaseAvailable]) return;

    NSPersistentStore *store = [[[self.context persistentStoreCoordinator] persistentStores] firstObject];
    NSString *uuid = [[store metadata] objectForKey:NSStoreUUIDKey];

    XCTAssertNotNil(uuid);
    XCTAssertNotNil([self.storeOptions objectForKey:[self schemaNameOptionKey]],
                    @"this test is about the schema option");

    NSError *error = nil;
    NSDictionary *read = [[self storeClass] metadataForPersistentStoreWithURL:self.storeURL
                                                                     options:self.storeOptions
                                                                       error:&error];

    XCTAssertEqualObjects([read objectForKey:NSStoreUUIDKey], uuid, @"%@", error);
    XCTAssertEqualObjects([read objectForKey:NSStoreTypeKey], [self storeType]);

    /* And a stamp written that way is the one this store then reads. */
    NSMutableDictionary *stamped = [read mutableCopy];

    [stamped setObject:@"written-by-url" forKey:@"CDTestStamp"];
    XCTAssertTrue([[self storeClass] setMetadata:stamped
                       forPersistentStoreWithURL:self.storeURL
                                         options:self.storeOptions
                                           error:&error], @"%@", error);

    NSManagedObjectContext *reopened = [self newContext];
    NSPersistentStore *again = [[[reopened persistentStoreCoordinator] persistentStores] firstObject];

    XCTAssertEqualObjects([[again metadata] objectForKey:@"CDTestStamp"], @"written-by-url");
    XCTAssertEqualObjects([[again metadata] objectForKey:NSStoreUUIDKey], uuid,
                          @"the stamp did not cost the store its identity");

#if !defined(__APPLE__)
    /* The coordinator's own options-aware methods reach the same place.
       Only here: Apple has those methods but no way to hand the options to
       a store class, so there they answer for the default schema. */
    NSDictionary *throughCoordinator =
        [NSPersistentStoreCoordinator metadataForPersistentStoreOfType:[self storeType]
                                                                  URL:self.storeURL
                                                              options:self.storeOptions
                                                                error:&error];

    XCTAssertEqualObjects([throughCoordinator objectForKey:NSStoreUUIDKey], uuid, @"%@", error);
    XCTAssertEqualObjects([throughCoordinator objectForKey:@"CDTestStamp"], @"written-by-url");
#endif
}

/* -- round trips ------------------------------------------------------ */

- (void)testInsertedObjectIsReadBackByAFreshStack
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *people = [self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened];

    XCTAssertEqual([people count], (NSUInteger)1);
    XCTAssertEqualObjects([[people firstObject] valueForKey:@"name"], @"Ada");
    XCTAssertEqualObjects([[people firstObject] valueForKey:@"age"], @36);
}

- (void)testEveryAttributeTypeRoundTrips
{
    if (![self databaseAvailable]) return;

    NSUUID *identifier = [NSUUID UUID];
    NSDate *birthday = [NSDate dateWithTimeIntervalSinceReferenceDate:123456.75];
    NSData *picture = [@"not really a picture" dataUsingEncoding:NSUTF8StringEncoding];
    NSURL *homepage = [NSURL URLWithString:@"https://example.org/ada"];
    NSDecimalNumber *balance = [NSDecimalNumber decimalNumberWithString:@"1234.56"];
    NSArray *settings = @[ @"dark", @42 ];

    NSManagedObject *person = [self insertPersonNamed:@"Ada" age:36];
    [person setValue:@(99.5) forKey:@"score"];
    [person setValue:@YES forKey:@"active"];
    [person setValue:birthday forKey:@"birthday"];
    [person setValue:identifier forKey:@"identifier"];
    [person setValue:picture forKey:@"picture"];
    [person setValue:balance forKey:@"balance"];
    [person setValue:homepage forKey:@"homepage"];
    [person setValue:settings forKey:@"settings"];

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *read = [[self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened] firstObject];

    XCTAssertEqualObjects([read valueForKey:@"name"], @"Ada");
    XCTAssertEqualObjects([read valueForKey:@"age"], @36);
    XCTAssertEqualObjects([read valueForKey:@"score"], @(99.5));
    XCTAssertEqualObjects([read valueForKey:@"active"], @YES);
    XCTAssertEqualObjects([read valueForKey:@"birthday"], birthday);
    XCTAssertEqualObjects([read valueForKey:@"identifier"], identifier);
    XCTAssertEqualObjects([read valueForKey:@"picture"], picture);
    XCTAssertEqualObjects([read valueForKey:@"balance"], balance);
    XCTAssertEqualObjects([read valueForKey:@"homepage"], homepage);
    XCTAssertEqualObjects([read valueForKey:@"settings"], settings);
}

- (void)testNilAttributesStayNil
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *read = [[self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened] firstObject];

    XCTAssertNil([read valueForKey:@"birthday"]);
    XCTAssertNil([read valueForKey:@"picture"]);
    XCTAssertNil([read valueForKey:@"employer"]);
}

- (void)testUpdateAndDelete
{
    if (![self databaseAvailable]) return;

    NSManagedObject *person = [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    [person setValue:@37 forKey:@"age"];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *read = [[self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened] firstObject];
    XCTAssertEqualObjects([read valueForKey:@"age"], @37);

    [self.context deleteObject:person];
    if (![self save]) return;

    NSManagedObjectContext *afterDelete = [self newContext];
    XCTAssertEqual([[self fetchPeopleWithPredicate:nil sortDescriptors:nil context:afterDelete] count],
                   (NSUInteger)0);
}

/* -- predicates ------------------------------------------------------- */

- (void)testComparisonPredicates
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"alan" age:41];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];

    NSArray *equal = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"name == %@", @"Ada"]
                                    sortDescriptors:nil context:reopened];
    XCTAssertEqual([equal count], (NSUInteger)1);

    NSArray *greater = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"age > %d", 40]
                                      sortDescriptors:nil context:reopened];
    XCTAssertEqual([greater count], (NSUInteger)2);

    NSArray *between = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"age BETWEEN {%d, %d}", 40, 44]
                                      sortDescriptors:nil context:reopened];
    XCTAssertEqual([between count], (NSUInteger)1);

    NSArray *in = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"name IN %@", @[ @"Ada", @"Grace" ]]
                                 sortDescriptors:nil context:reopened];
    XCTAssertEqual([in count], (NSUInteger)2);
}

- (void)testStringMatchingIsCaseSensitiveUnlessAskedOtherwise
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    [self insertPersonNamed:@"alan" age:41];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];

    NSArray *sensitive = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"name BEGINSWITH %@", @"A"]
                                        sortDescriptors:nil context:reopened];
    XCTAssertEqual([sensitive count], (NSUInteger)1);

    NSArray *insensitive = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"name BEGINSWITH[c] %@", @"a"]
                                          sortDescriptors:nil context:reopened];
    XCTAssertEqual([insensitive count], (NSUInteger)2);

    NSArray *equalInsensitive = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"name ==[c] %@", @"ADA"]
                                               sortDescriptors:nil context:reopened];
    XCTAssertEqual([equalInsensitive count], (NSUInteger)1);
}

/* A literal % in the constant is data, not a wildcard. */
- (void)testWildcardCharactersInAConstantAreEscaped
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"100%" age:1];
    [self insertPersonNamed:@"100 percent" age:2];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *people = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"name CONTAINS %@", @"0%"]
                                     sortDescriptors:nil context:reopened];

    XCTAssertEqual([people count], (NSUInteger)1);
    XCTAssertEqualObjects([[people firstObject] valueForKey:@"name"], @"100%");
}

- (void)testSortDescriptorsAndFetchLimit
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"alan" age:41];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *byAge = [self fetchPeopleWithPredicate:nil
                                    sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"age" ascending:NO] ]
                                            context:reopened];

    XCTAssertEqualObjects([[byAge firstObject] valueForKey:@"name"], @"Grace");

    NSArray *byName = [self fetchPeopleWithPredicate:nil
                                     sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name"
                                                                                      ascending:YES
                                                                                       selector:@selector(caseInsensitiveCompare:)] ]
                                             context:reopened];

    XCTAssertEqualObjects([[byName firstObject] valueForKey:@"name"], @"Ada");
    XCTAssertEqualObjects([[byName objectAtIndex:1] valueForKey:@"name"], @"alan");

    NSFetchRequest *limited = [[NSFetchRequest alloc] init];
    [limited setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [limited setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"age" ascending:YES] ]];
    [limited setFetchOffset:1];
    [limited setFetchLimit:1];

    NSError *error = nil;
    NSArray *page = [reopened executeFetchRequest:limited error:&error];

    XCTAssertEqual([page count], (NSUInteger)1);
    XCTAssertEqualObjects([[page firstObject] valueForKey:@"name"], @"alan");
}

/* Text is ordered by code point, sorted and compared, as Core Data's
   SQLite store orders it: a precomposed é after z, a character past the
   BMP after one before it. */
- (void)testTextIsOrderedByCodePoint
{
    if (![self databaseAvailable]) return;

    for (NSString *name in @[ @"z", @"é", @"f", @"\U0001F600", @"ａ", @"e", @"E" ])
        [self insertPersonNamed:name age:1];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *sorted = [self fetchPeopleWithPredicate:nil
                                     sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]
                                             context:reopened];
    XCTAssertEqualObjects([sorted valueForKey:@"name"],
                          (@[ @"E", @"e", @"f", @"z", @"é", @"ａ", @"\U0001F600" ]));

    NSArray *before = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"name < 'f'"]
                                     sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]
                                             context:reopened];
    XCTAssertEqualObjects([before valueForKey:@"name"], (@[ @"E", @"e" ]));
}

static NSInteger CDCompareUUIDBytes(id a, id b, void *unused)
{
    uuid_t x, y;
    [(NSUUID *)a getUUIDBytes:x];
    [(NSUUID *)b getUUIDBytes:y];
    int order = memcmp(x, y, sizeof(uuid_t));
    return order < 0 ? NSOrderedAscending : order > 0 ? NSOrderedDescending : NSOrderedSame;
}

- (void)testUUIDOrderingPredicateAndSort
{
    if (![self databaseAvailable]) return;

    NSMutableArray *uuids = [NSMutableArray array];
    for (int i = 0; i < 24; i++) {
        uuid_t bytes;
        [[NSUUID UUID] getUUIDBytes:bytes];
        if (i % 4 == 0) bytes[0] |= 0x80;
        if (i % 4 == 1) bytes[0] &= 0x7f;
        NSUUID *uuid = [[NSUUID alloc] initWithUUIDBytes:bytes];
        [uuids addObject:uuid];
        NSManagedObject *person = [self insertPersonNamed:[uuid UUIDString] age:i];
        [person setValue:uuid forKey:@"identifier"];
    }
    if (![self save]) return;

    NSArray *sorted = [uuids sortedArrayUsingFunction:CDCompareUUIDBytes context:NULL];
    NSMutableArray *expected = [NSMutableArray array];
    for (NSUInteger i = 8; i < 13; i++)
        [expected addObject:[[sorted objectAtIndex:i] UUIDString]];

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"identifier > %@", [sorted objectAtIndex:7]]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"identifier" ascending:YES] ]];
    [fetch setFetchLimit:5];

    NSError *error = nil;
    NSArray *page = nil;
    @try {
        page = [reopened executeFetchRequest:fetch error:&error];
    } @catch (NSException *exception) {
        XCTFail(@"the fetch raised: %@", exception);
    }
    XCTAssertNotNil(page, @"%@", error);
    XCTAssertEqualObjects([page valueForKey:@"name"], expected);

    [fetch setPredicate:[NSPredicate predicateWithFormat:@"identifier BETWEEN %@",
                                                         @[ [sorted objectAtIndex:3], [sorted objectAtIndex:5] ]]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"identifier" ascending:NO] ]];
    [fetch setFetchLimit:0];
    page = nil;
    @try {
        page = [reopened executeFetchRequest:fetch error:&error];
    } @catch (NSException *exception) {
        XCTFail(@"the fetch raised: %@", exception);
    }
    XCTAssertEqualObjects([page valueForKey:@"name"],
                          (@[ [[sorted objectAtIndex:5] UUIDString], [[sorted objectAtIndex:4] UUIDString],
                              [[sorted objectAtIndex:3] UUIDString] ]));
}

/* A fetch with a batch size answers with every object, in order.  On
   FreeCoreData the objects are registered a batch at a time, their rows
   read a batch to a query, as Apple's SQLite store does; Apple's framework
   does not batch for an incremental store, so only the answer is checked
   there. */
- (void)testABatchedFetchAnswersWithEveryObjectABatchAtATime
{
    if (![self databaseAvailable]) return;

    for (int i = 0; i < 25; i++)
        [self insertPersonNamed:[NSString stringWithFormat:@"p%02d", i] age:i];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]];
    [fetch setFetchBatchSize:10];

    NSError *error = nil;
    NSArray *found = [reopened executeFetchRequest:fetch error:&error];
    BOOL batches = (NSClassFromString(@"CDBatchFaultingArray") != nil);

    XCTAssertEqual([found count], (NSUInteger)25, @"%@", error);
    if (batches)
        XCTAssertEqual([[reopened registeredObjects] count], (NSUInteger)0);

    NSManagedObject *twelfth = [found objectAtIndex:12];

    if (batches)
        XCTAssertEqual([[reopened registeredObjects] count], (NSUInteger)10);
    XCTAssertEqualObjects([twelfth valueForKey:@"name"], @"p12");
    XCTAssertEqualObjects([twelfth valueForKey:@"age"], @12);

    NSMutableArray *names = [NSMutableArray array];

    for (NSManagedObject *person in found)
        [names addObject:[person valueForKey:@"name"]];
    XCTAssertEqual([names count], (NSUInteger)25);
    XCTAssertEqualObjects([names lastObject], @"p24");

    [fetch setFetchLimit:5];
    [fetch setFetchOffset:20];
    XCTAssertEqualObjects([[[reopened executeFetchRequest:fetch error:NULL] firstObject] valueForKey:@"name"], @"p20");
}

/* The rows of a fetch's faults are read with the fetch, but a fault fired
   after another context saved its row through the same coordinator reads
   the row as it then is. */
- (void)testAFaultReadsItsRowAsSavedAfterItsFetch
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    [self insertPersonNamed:@"Grace" age:45];
    if (![self save]) return;

    NSManagedObjectContext *reader = [self newContext];
    NSManagedObjectContext *writer = [[NSManagedObjectContext alloc] init];
    [writer setPersistentStoreCoordinator:[reader persistentStoreCoordinator]];

    NSArray *read = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"name == %@", @"Ada"] sortDescriptors:nil context:reader];
    NSArray *written = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"name == %@", @"Ada"] sortDescriptors:nil context:writer];

    XCTAssertTrue([[read firstObject] isFault]);
    [[written firstObject] setValue:@37 forKey:@"age"];
    XCTAssertTrue([writer save:NULL]);
    XCTAssertEqualObjects([[read firstObject] valueForKey:@"age"], @37);

    NSManagedObjectContext *fresh = [self newContext];
    NSArray *both = [self fetchPeopleWithPredicate:nil sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ] context:fresh];
    XCTAssertEqualObjects([both valueForKey:@"name"], (@[ @"Ada", @"Grace" ]));
    XCTAssertEqualObjects([both valueForKey:@"age"], (@[ @37, @45 ]));
}

#if !defined(__APPLE__)
/* The age of the person objectID names, read as a request on a server
   would: in a context of its own, let go of after. */
- (NSNumber *)ageOf:(NSManagedObjectID *)objectID inCoordinator:(NSPersistentStoreCoordinator *)coordinator
{
    NSNumber *age = nil;
    @autoreleasepool {
        NSManagedObjectContext *request = [[NSManagedObjectContext alloc] init];
        [request setPersistentStoreCoordinator:coordinator];
        NSManagedObjectID *local = [coordinator managedObjectIDForURIRepresentation:[objectID URIRepresentation]];
        age = [[request objectWithID:local] valueForKey:@"age"];
    }
    return age;
}

/* Not Apple's: with CDRowCacheRetainedRowsOption, the contexts a server
   makes and lets go of, one for each request, fill their faults from the
   rows its coordinator kept from the requests before - not seeing another
   process's write until the row outlives CDRowCacheRetentionIntervalOption. */
- (void)testRequestsFillTheirFaultsFromTheRowsKeptForNoContext
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    NSDictionary *options = self.storeOptions;
    NSMutableDictionary *retaining = [options mutableCopy];
    [retaining setObject:@100 forKey:CDRowCacheRetainedRowsOption];
    [retaining setObject:@0.5 forKey:CDRowCacheRetentionIntervalOption];
    self.storeOptions = retaining;
    NSPersistentStoreCoordinator *server = [[self newContext] persistentStoreCoordinator];
    self.storeOptions = options;

    XCTAssertEqualObjects([self ageOf:[ada objectID] inCoordinator:server], @36);
    [ada setValue:@37 forKey:@"age"];
    if (![self save]) return;
    XCTAssertEqualObjects([self ageOf:[ada objectID] inCoordinator:server], @36, @"the row kept from the request before");
    [NSThread sleepForTimeInterval:0.75];
    XCTAssertEqualObjects([self ageOf:[ada objectID] inCoordinator:server], @37, @"past the retention interval: the server's");
}
#endif

/* -- external binary data ---------------------------------------------- */

static NSData *CDSQLFilled(NSUInteger length, char fill)
{
    NSMutableData *data = [NSMutableData dataWithLength:length];
    memset([data mutableBytes], fill, length);
    return data;
}

/* The portrait column of the person named name, as stored. */
- (NSData *)storedPortraitOf:(NSString *)name inContext:(NSManagedObjectContext *)context
{
    id<CDSQLStoreCatalogue> store = (id)[[[context persistentStoreCoordinator] persistentStores] firstObject];
    id<CDSQLCatalogueRows> rows = [store execute:@"SELECT \"ZPORTRAIT\" FROM \"ZPERSON\" WHERE \"ZNAME\" = $1"
                                      parameters:@[ name ] error:NULL];
    if ([rows rowCount] == 0 || [rows isNullAtRow:0 column:0])
        return nil;
    return [rows dataAtRow:0 column:0];
}

/* Given no external data store, a store keeps every value of an attribute
   that allows external storage in its row - behind a 1, in the SQLite
   store's format, however large. */
- (void)testExternalValuesStayInTheirRowsWithoutAnExternalDataStore
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    [ada setValue:CDSQLFilled(300000, 'a') forKey:@"portrait"];
    if (![self save]) return;

    NSData *stored = [self storedPortraitOf:@"Ada" inContext:self.context];
    XCTAssertEqual([stored length], (NSUInteger)300001);
    XCTAssertEqual(((const uint8_t *)[stored bytes])[0], 1);

    NSManagedObjectContext *reopened = [self newContext];
    XCTAssertEqualObjects([[self personNamed:@"Ada" inContext:reopened] valueForKey:@"portrait"], CDSQLFilled(300000, 'a'));
}

/* Given one (CDExternalDataStoreOption), a store keeps a value larger than
   128 KiB there, under a name its row holds behind a 2, and lets go of it
   when the value is written over or the row deleted - by a save or a
   batch request. */
- (void)testExternalValuesAreKeptInTheExternalDataStoreGiven
{
    if (![self databaseAvailable]) return;

    CDSQLMemoryExternalDataStore *memory = [[CDSQLMemoryExternalDataStore alloc] init];
    NSMutableDictionary *options = [self.storeOptions mutableCopy];
    options[@"CDExternalDataStoreOption"] = memory;
    self.storeOptions = options;
    self.context = [self newContext];

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    [ada setValue:CDSQLFilled(300000, 'a') forKey:@"portrait"];
    NSManagedObject *grace = [self insertPersonNamed:@"Grace" age:45];
    [grace setValue:CDSQLFilled(10, 'g') forKey:@"portrait"];
    if (![self save]) return;

    XCTAssertEqual([memory.kept count], (NSUInteger)1);
    NSData *stored = [self storedPortraitOf:@"Ada" inContext:self.context];
    XCTAssertEqual([stored length], (NSUInteger)38);
    XCTAssertEqual(((const uint8_t *)[stored bytes])[0], 2);
    NSString *name = [[NSString alloc] initWithBytes:(const uint8_t *)[stored bytes] + 1 length:36 encoding:NSASCIIStringEncoding];
    XCTAssertEqualObjects([memory.kept allKeys], @[ name ]);
    XCTAssertEqual([[self storedPortraitOf:@"Grace" inContext:self.context] length], (NSUInteger)11);

    NSManagedObjectContext *reopened = [self newContext];
    XCTAssertEqualObjects([[self personNamed:@"Ada" inContext:reopened] valueForKey:@"portrait"], CDSQLFilled(300000, 'a'));

    [ada setValue:@37 forKey:@"age"];
    XCTAssertTrue([self save]);
    XCTAssertEqualObjects([memory.kept allKeys], @[ name ], @"an unchanged value keeps its name");

    [ada setValue:CDSQLFilled(200000, 'b') forKey:@"portrait"];
    XCTAssertTrue([self save]);
    XCTAssertEqual([memory.kept count], (NSUInteger)1);
    XCTAssertNil(memory.kept[name], @"the value written over is let go of");

    NSBatchUpdateRequest *update = [[NSBatchUpdateRequest alloc] initWithEntityName:@"Person"];
    update.propertiesToUpdate = @{ @"portrait" : CDSQLFilled(150000, 'u') };
    XCTAssertNotNil([self.context executeRequest:update error:NULL]);
    XCTAssertEqual([memory.kept count], (NSUInteger)2, @"a value of its own for each row");

    [self.context reset];   /* the batch update moved the rows on */
    ada = [self personNamed:@"Ada" inContext:self.context];
    [self.context deleteObject:ada];
    XCTAssertTrue([self save]);
    XCTAssertEqual([memory.kept count], (NSUInteger)1);

    NSFetchRequest *everyone = [[NSFetchRequest alloc] init];
    [everyone setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    NSBatchDeleteRequest *delete = [[NSBatchDeleteRequest alloc] initWithFetchRequest:everyone];
    XCTAssertNotNil([self.context executeRequest:delete error:NULL]);
    XCTAssertEqual([memory.kept count], (NSUInteger)0);
}

/* A save whose external data store fails a write (a network gone) fails,
   and leaves behind neither its rows nor what it had written. */
- (void)testASaveWhoseExternalWriteFailsLeavesNothingBehind
{
    if (![self databaseAvailable]) return;

    CDSQLMemoryExternalDataStore *memory = [[CDSQLMemoryExternalDataStore alloc] init];
    NSMutableDictionary *options = [self.storeOptions mutableCopy];
    options[@"CDExternalDataStoreOption"] = memory;
    self.storeOptions = options;
    self.context = [self newContext];

    memory.writesBeforeFailing = 1;
    [[self insertPersonNamed:@"Ada" age:36] setValue:CDSQLFilled(200000, 'a') forKey:@"portrait"];
    [[self insertPersonNamed:@"Grace" age:45] setValue:CDSQLFilled(200000, 'g') forKey:@"portrait"];
    NSError *error = nil;
    XCTAssertFalse([self.context save:&error]);
    XCTAssertEqual(error.code, (NSInteger)NSURLErrorTimedOut);
    XCTAssertEqual([memory.kept count], (NSUInteger)0, @"what it wrote is gone again");

    NSManagedObjectContext *fresh = [self newContext];
    XCTAssertEqual([[self fetchPeopleWithPredicate:nil sortDescriptors:nil context:fresh] count], (NSUInteger)0);
}

/* The fixture's model, with picture - a plain Binary Data attribute -
   allowing external storage or not. */
static NSManagedObjectModel *CDSQLModelWithExternalPictures(BOOL external)
{
    NSManagedObjectModel *model = CDSQLTestModel();
    [[[[model entitiesByName] objectForKey:@"Person"] attributesByName][@"picture"] setAllowsExternalBinaryDataStorage:external];
    return model;
}

- (NSManagedObjectContext *)contextMigratingToModel:(NSManagedObjectModel *)model external:(id)external
{
    NSMutableDictionary *options = [self.storeOptions mutableCopy];
    options[[self migrateSchemaOptionKey]] = @YES;
    options[NSIgnorePersistentStoreVersioningOption] = @YES;
    if (external != nil)
        options[@"CDExternalDataStoreOption"] = external;

    NSPersistentStoreCoordinator *coordinator = [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    NSError *error = nil;
    XCTAssertNotNil([coordinator addPersistentStoreWithType:[self storeType] configuration:nil URL:self.storeURL
                                                   options:options error:&error], @"migration failed: %@", error);
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] init];
    [context setPersistentStoreCoordinator:coordinator];
    return context;
}

/* Values whose first byte is what marks a value in the row (1) or kept
   elsewhere (2), one small, one large, and none. */
static NSDictionary *CDSQLMigratedPictures(void)
{
    NSMutableData *one = [CDSQLFilled(10, 'x') mutableCopy], *two = [CDSQLFilled(40, 'y') mutableCopy];
    ((uint8_t *)[one mutableBytes])[0] = 1;
    ((uint8_t *)[two mutableBytes])[0] = 2;
    return @{ @"Small" : CDSQLFilled(10, 's'), @"Starts1" : one, @"Starts2" : two,
              @"Large" : CDSQLFilled(300000, 'L'), @"None" : [NSNull null] };
}

- (NSData *)storedPictureOf:(NSString *)name inContext:(NSManagedObjectContext *)context
{
    id<CDSQLStoreCatalogue> store = (id)[[[context persistentStoreCoordinator] persistentStores] firstObject];
    id<CDSQLCatalogueRows> rows = [store execute:@"SELECT \"ZPICTURE\" FROM \"ZPERSON\" WHERE \"ZNAME\" = $1"
                                      parameters:@[ name ] error:NULL];
    if ([rows rowCount] == 0 || [rows isNullAtRow:0 column:0])
        return nil;
    return [rows dataAtRow:0 column:0];
}

- (void)assertPicturesReadBackIn:(NSManagedObjectContext *)context
{
    NSDictionary *pictures = CDSQLMigratedPictures();
    for (NSString *name in pictures) {
        id picture = [[self personNamed:name inContext:context] valueForKey:@"picture"];
        if (pictures[name] == [NSNull null])
            XCTAssertNil(picture, @"None stays none");
        else
            XCTAssertEqualObjects(picture, pictures[name], @"%@", name);
    }
}

/* A schema migration that makes a column's attribute allow external
   storage brings its values into that format - each a byte in front, a
   large one into the external data store - and one that stops it gives
   them back as they were, and lets go of what was kept elsewhere. */
- (void)testMigratingAColumnIntoExternalStorageAndOut
{
    if (![self databaseAvailable]) return;

    NSDictionary *pictures = CDSQLMigratedPictures();
    for (NSString *name in pictures) {
        NSManagedObject *person = [self insertPersonNamed:name age:1];
        if (pictures[name] != [NSNull null])
            [person setValue:pictures[name] forKey:@"picture"];
    }
    if (![self save]) return;
    self.context = nil;

    CDSQLMemoryExternalDataStore *memory = [[CDSQLMemoryExternalDataStore alloc] init];
    NSManagedObjectContext *into = [self contextMigratingToModel:CDSQLModelWithExternalPictures(YES) external:memory];
    XCTAssertEqualObjects([self storedPictureOf:@"Small" inContext:into], ([@"\001ssssssssss" dataUsingEncoding:NSASCIIStringEncoding]));
    XCTAssertEqual([[self storedPictureOf:@"Starts1" inContext:into] length], (NSUInteger)11);
    XCTAssertEqual(((const uint8_t *)[[self storedPictureOf:@"Large" inContext:into] bytes])[0], 2);
    XCTAssertNil([self storedPictureOf:@"None" inContext:into]);
    XCTAssertEqual([memory.kept count], (NSUInteger)1);
    [self assertPicturesReadBackIn:into];
    into = nil;

    NSManagedObjectContext *again = [self contextMigratingToModel:CDSQLModelWithExternalPictures(YES) external:memory];
    XCTAssertEqual([[self storedPictureOf:@"Small" inContext:again] length], (NSUInteger)11, @"converted once, not again");
    again = nil;

    NSManagedObjectContext *outOf = [self contextMigratingToModel:CDSQLModelWithExternalPictures(NO) external:memory];
    XCTAssertEqualObjects([self storedPictureOf:@"Starts2" inContext:outOf], pictures[@"Starts2"]);
    XCTAssertEqualObjects([self storedPictureOf:@"Large" inContext:outOf], pictures[@"Large"]);
    XCTAssertEqual([memory.kept count], (NSUInteger)0, @"what was kept elsewhere is let go of");
    [self assertPicturesReadBackIn:outOf];
}

/* -- permanent IDs ------------------------------------------------------ */

static long long CDSQLPrimaryKeyOf(NSManagedObject *object)
{
    return [[[[[object objectID] URIRepresentation] lastPathComponent] substringFromIndex:1] longLongValue];
}

- (long long)maxKeyOf:(NSString *)entityName inContext:(NSManagedObjectContext *)context
{
    id<CDSQLStoreCatalogue> store = (id)[[[context persistentStoreCoordinator] persistentStores] firstObject];
    id<CDSQLCatalogueRows> rows = [store execute:@"SELECT \"Z_MAX\" FROM \"Z_PRIMARYKEY\" WHERE \"Z_NAME\" = $1"
                                      parameters:@[ entityName ] error:NULL];
    return ([rows rowCount] > 0) ? [[rows stringAtRow:0 column:0] longLongValue] : -1;
}

/* Persons, managers (a subentity of Person) and companies, in turn. */
- (NSArray *)insertKeyed:(int)count inContext:(NSManagedObjectContext *)context
{
    NSMutableArray *objects = [NSMutableArray array];
    for (int i = 0; i < count; i++)
        [objects addObject:[NSEntityDescription insertNewObjectForEntityForName:(i % 3 == 0) ? @"Person" : (i % 3 == 1) ? @"Manager" : @"Company"
                                                         inManagedObjectContext:context]];
    return objects;
}

/* The keys of objects whose root is root (Person for a manager). */
static NSSet *CDSQLKeysOfRoot(NSArray *objects, NSString *root)
{
    NSMutableSet *keys = [NSMutableSet set];
    for (NSManagedObject *object in objects) {
        NSEntityDescription *entity = [object entity];
        while ([entity superentity] != nil)
            entity = [entity superentity];
        if ([[entity name] isEqualToString:root])
            [keys addObject:@(CDSQLPrimaryKeyOf(object))];
    }
    return keys;
}

static NSSet *CDSQLKeysFrom(long long first, long long last)
{
    NSMutableSet *keys = [NSMutableSet set];
    for (long long key = first; key <= last; key++)
        [keys addObject:@(key)];
    return keys;
}

/* New objects' keys come a block to each root entity: an entity and its
   subentities draw from one key space, the keys are distinct and leave
   no gap, Z_MAX is the highest handed out, and another context's save
   reuses none. */
- (void)testPermanentIDsComeInABlockForEachRootEntity
{
    if (![self databaseAvailable]) return;

    long long people = [self maxKeyOf:@"Person" inContext:self.context];
    long long companies = [self maxKeyOf:@"Company" inContext:self.context];
    NSArray *objects = [self insertKeyed:90 inContext:self.context];
    NSError *error = nil;
    XCTAssertTrue([self.context obtainPermanentIDsForObjects:objects error:&error], @"%@", error);
    XCTAssertEqualObjects(CDSQLKeysOfRoot(objects, @"Person"), CDSQLKeysFrom(people + 1, people + 60), @"Person and Manager share a key space");
    XCTAssertEqualObjects(CDSQLKeysOfRoot(objects, @"Company"), CDSQLKeysFrom(companies + 1, companies + 30));
    XCTAssertEqual([self maxKeyOf:@"Person" inContext:self.context], people + 60);
    XCTAssertEqual([self maxKeyOf:@"Company" inContext:self.context], companies + 30);
    for (NSManagedObject *object in objects)
        if ([[[object entity] name] isEqualToString:@"Person"] || [[[object entity] name] isEqualToString:@"Manager"])
            [object setValue:@"someone" forKey:@"name"];
    if (![self save]) return;

    NSManagedObjectContext *later = [self newContext];
    NSArray *more = [self insertKeyed:9 inContext:later];
    for (NSManagedObject *object in more)
        if (![[[object entity] name] isEqualToString:@"Company"])
            [object setValue:@"someone" forKey:@"name"];
    XCTAssertTrue([later save:&error], @"%@", error);
    XCTAssertEqualObjects(CDSQLKeysOfRoot(more, @"Person"), CDSQLKeysFrom(people + 61, people + 66));
    XCTAssertEqualObjects(CDSQLKeysOfRoot(more, @"Company"), CDSQLKeysFrom(companies + 31, companies + 33));
}

/* New rows go to the server many to a statement: 250 people - two full
   statements and a shorter one - each with its own values, a to-one, a
   value kept externally and a nil, read back as they were written. */
- (void)testManyNewRowsAreWrittenAsTheyWere
{
    if (![self databaseAvailable]) return;

    CDSQLMemoryExternalDataStore *memory = [[CDSQLMemoryExternalDataStore alloc] init];
    NSMutableDictionary *options = [self.storeOptions mutableCopy];
    options[@"CDExternalDataStoreOption"] = memory;
    self.storeOptions = options;
    self.context = [self newContext];

    NSManagedObject *company = [NSEntityDescription insertNewObjectForEntityForName:@"Company" inManagedObjectContext:self.context];
    [company setValue:@"Bletchley" forKey:@"name"];
    for (int i = 0; i < 250; i++) {
        NSManagedObject *person = [self insertPersonNamed:[NSString stringWithFormat:@"P%03d", i] age:i];
        if (i % 2 == 0)
            [person setValue:company forKey:@"employer"];
        if (i % 50 == 7)
            [person setValue:CDSQLFilled(150000, (char)('a' + i % 26)) forKey:@"portrait"];
        if (i % 3 != 0)
            [person setValue:@(i + 0.5) forKey:@"score"];
    }
    if (![self save]) return;
    XCTAssertEqual([memory.kept count], (NSUInteger)5);

    NSManagedObjectContext *fresh = [self newContext];
    NSArray *people = [self fetchPeopleWithPredicate:nil sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ] context:fresh];
    XCTAssertEqual([people count], (NSUInteger)250);
    for (int i = 0; i < (int)[people count]; i++) {
        NSManagedObject *person = people[i];
        XCTAssertEqualObjects([person valueForKey:@"name"], ([NSString stringWithFormat:@"P%03d", i]));
        XCTAssertEqualObjects([person valueForKey:@"age"], @(i));
        XCTAssertEqualObjects([[person valueForKey:@"employer"] valueForKey:@"name"], (i % 2 == 0) ? @"Bletchley" : nil, @"P%03d", i);
        XCTAssertEqualObjects([person valueForKey:@"portrait"], (i % 50 == 7) ? CDSQLFilled(150000, (char)('a' + i % 26)) : nil, @"P%03d", i);
        XCTAssertEqualObjects([person valueForKey:@"score"], (i % 3 != 0) ? @(i + 0.5) : nil, @"P%03d", i);
    }
}

/* Rows changed many to a statement, and deleted many to a statement: 250
   people changed - their values, their employer, a value kept externally,
   some to nil - read back as changed; then friends made, and 200 of them
   deleted, the join rows and external values they had going with them. */
- (void)testManyRowsAreChangedAndDeletedAsTheyWere
{
    if (![self databaseAvailable]) return;

    CDSQLMemoryExternalDataStore *memory = [[CDSQLMemoryExternalDataStore alloc] init];
    NSMutableDictionary *options = [self.storeOptions mutableCopy];
    options[@"CDExternalDataStoreOption"] = memory;
    self.storeOptions = options;
    self.context = [self newContext];

    NSManagedObject *company = [NSEntityDescription insertNewObjectForEntityForName:@"Company" inManagedObjectContext:self.context];
    [company setValue:@"Bletchley" forKey:@"name"];
    NSMutableArray *people = [NSMutableArray array];
    for (int i = 0; i < 250; i++) {
        NSManagedObject *person = [self insertPersonNamed:[NSString stringWithFormat:@"P%03d", i] age:i];
        [person setValue:company forKey:@"employer"];
        [person setValue:@(i + 0.5) forKey:@"score"];
        if (i % 50 == 2)
            [person setValue:CDSQLFilled(150000, 'x') forKey:@"portrait"];
        [people addObject:person];
    }
    if (![self save]) return;
    XCTAssertEqual([memory.kept count], (NSUInteger)5);

    for (int i = 0; i < 250; i++) {
        NSManagedObject *person = people[i];
        [person setValue:@(i * 2) forKey:@"age"];
        if (i % 2 == 1)
            [person setValue:nil forKey:@"employer"];
        if (i % 3 == 0)
            [person setValue:nil forKey:@"score"];
        if (i % 50 == 7)
            [person setValue:CDSQLFilled(150000, 'y') forKey:@"portrait"];
        if (i % 50 == 2)
            [person setValue:nil forKey:@"portrait"];
    }
    if (![self save]) return;
    XCTAssertEqual([memory.kept count], (NSUInteger)5, @"the five let go of, five others kept");

    NSManagedObjectContext *fresh = [self newContext];
    NSArray *read = [self fetchPeopleWithPredicate:nil sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ] context:fresh];
    XCTAssertEqual([read count], (NSUInteger)250);
    for (int i = 0; i < (int)[read count]; i++) {
        NSManagedObject *person = read[i];
        XCTAssertEqualObjects([person valueForKey:@"age"], @(i * 2), @"P%03d", i);
        XCTAssertEqualObjects([[person valueForKey:@"employer"] valueForKey:@"name"], (i % 2 == 0) ? @"Bletchley" : nil, @"P%03d", i);
        XCTAssertEqualObjects([person valueForKey:@"score"], (i % 3 == 0) ? nil : @(i + 0.5), @"P%03d", i);
        XCTAssertEqualObjects([person valueForKey:@"portrait"], (i % 50 == 7) ? CDSQLFilled(150000, 'y') : nil, @"P%03d", i);
    }

    for (int i = 0; i < 249; i++)
        [[people[i] mutableSetValueForKey:@"friends"] addObject:people[i + 1]];
    if (![self save]) return;

    for (int i = 0; i < 250; i++)
        if (i % 5 != 0)
            [self.context deleteObject:people[i]];
    if (![self save]) return;
    XCTAssertEqual([memory.kept count], (NSUInteger)0, @"the portraits were all of people deleted");

    NSManagedObjectContext *after = [self newContext];
    NSArray *left = [self fetchPeopleWithPredicate:nil sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ] context:after];
    XCTAssertEqual([left count], (NSUInteger)50);
    for (NSManagedObject *person in left) {
        XCTAssertEqual([[person valueForKey:@"friends"] count], (NSUInteger)0, @"%@'s friend was deleted", [person valueForKey:@"name"]);
        XCTAssertEqual([[person valueForKey:@"friendOf"] count], (NSUInteger)0, @"%@'s friend was deleted", [person valueForKey:@"name"]);
    }
}

/* A store that cannot give every object its key gives none: no object
   takes a permanent ID, and Person's Z_MAX is as it was.  Made to fail
   by taking away Company's key row; FreeCoreData's alone, as it is the
   context that asks for all the objects at once. */
- (void)testPermanentIDsAreAllOrNothing
{
    if (![self databaseAvailable]) return;
    if (NSClassFromString(@"CDBatchFaultingArray") == nil) return;

    long long people = [self maxKeyOf:@"Person" inContext:self.context];
    id<CDSQLStoreCatalogue> store = (id)[[[self.context persistentStoreCoordinator] persistentStores] firstObject];
    [store execute:@"DELETE FROM \"Z_PRIMARYKEY\" WHERE \"Z_NAME\" = $1" parameters:@[ @"Company" ] error:NULL];

    NSArray *objects = [self insertKeyed:30 inContext:self.context];
    NSError *error = nil;
    XCTAssertFalse([self.context obtainPermanentIDsForObjects:objects error:&error]);
    XCTAssertNotNil(error);
    for (NSManagedObject *object in objects)
        XCTAssertTrue([[object objectID] isTemporaryID], @"%@ took no permanent ID", [[object entity] name]);
    XCTAssertEqual([self maxKeyOf:@"Person" inContext:self.context], people, @"Person's keys were not taken");
}

- (void)testCountResultType
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    [self insertPersonNamed:@"Grace" age:45];
    if (![self save]) return;

    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"age > %d", 40]];

    NSError *error = nil;
    NSManagedObjectContext *reopened = [self newContext];
    NSUInteger count = [reopened countForFetchRequest:fetch error:&error];

    XCTAssertEqual(count, (NSUInteger)1, @"count failed: %@", error);
}

/* A long IN list is still a predicate the database can answer.  The store
   used to give up past nine hundred elements and filter in memory, which
   reads the whole table; the real limit is how many parameters one
   statement may carry, which the dialect knows and which is far larger. */
- (void)testLongInListIsTranslated
{
    if (![self databaseAvailable]) return;

    NSUInteger const listSize = 950;   /* past the cap this store used to have */
    NSMutableArray *names = [NSMutableArray array];

    for (NSUInteger i = 0; i < 1000; i++) {
        NSString *name = [NSString stringWithFormat:@"person-%04lu", (unsigned long)i];

        [self insertPersonNamed:name age:(int)i];

        if (i < listSize)
            [names addObject:name];
    }

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *found = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"name IN %@", names]
                                    sortDescriptors:nil
                                            context:reopened];

    XCTAssertEqual([found count], listSize);

    /* And the same list narrowed by something else, so the IN is one part
       of a larger statement rather than the whole of it. */
    NSPredicate *narrowed = [NSCompoundPredicate andPredicateWithSubpredicates:@[
        [NSPredicate predicateWithFormat:@"name IN %@", names],
        [NSPredicate predicateWithFormat:@"age < %d", 100] ]];

    found = [self fetchPeopleWithPredicate:narrowed sortDescriptors:nil context:reopened];

    XCTAssertEqual([found count], (NSUInteger)100);
}

/* -- relationships ---------------------------------------------------- */

- (void)testToOneRelationshipRoundTripsAndFaults
{
    if (![self databaseAvailable]) return;

    NSManagedObject *company = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                            inManagedObjectContext:self.context];
    [company setValue:@"Bletchley" forKey:@"name"];

    NSManagedObject *person = [self insertPersonNamed:@"Ada" age:36];
    [person setValue:company forKey:@"employer"];

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *read = [[self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened] firstObject];
    NSManagedObject *employer = [read valueForKey:@"employer"];

    XCTAssertNotNil(employer);
    XCTAssertEqualObjects([employer valueForKey:@"name"], @"Bletchley");
}

- (void)testToOneRelationshipIsSearchable
{
    if (![self databaseAvailable]) return;

    NSManagedObject *company = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                            inManagedObjectContext:self.context];
    [company setValue:@"Bletchley" forKey:@"name"];

    [[self insertPersonNamed:@"Ada" age:36] setValue:company forKey:@"employer"];
    [self insertPersonNamed:@"Grace" age:45];

    if (![self save]) return;

    NSArray *employed = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"employer != nil"]
                                       sortDescriptors:nil context:self.context];

    XCTAssertEqual([employed count], (NSUInteger)1);
    XCTAssertEqualObjects([[employed firstObject] valueForKey:@"name"], @"Ada");
}

- (void)testOrderedToManyKeepsItsOrder
{
    if (![self databaseAvailable]) return;

    NSManagedObject *company = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                            inManagedObjectContext:self.context];
    [company setValue:@"Bletchley" forKey:@"name"];

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    NSManagedObject *grace = [self insertPersonNamed:@"Grace" age:45];
    NSManagedObject *alan = [self insertPersonNamed:@"alan" age:41];

    [company setValue:[NSOrderedSet orderedSetWithObjects:grace, ada, alan, nil] forKey:@"employees"];

    if (![self save]) return;

    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Company"]];

    NSError *error = nil;
    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *read = [[reopened executeFetchRequest:fetch error:&error] firstObject];
    NSOrderedSet *employees = [read valueForKey:@"employees"];

    XCTAssertEqual([employees count], (NSUInteger)3);
    XCTAssertEqualObjects([[employees objectAtIndex:0] valueForKey:@"name"], @"Grace");
    XCTAssertEqualObjects([[employees objectAtIndex:1] valueForKey:@"name"], @"Ada");
    XCTAssertEqualObjects([[employees objectAtIndex:2] valueForKey:@"name"], @"alan");
}

- (void)testManyToManyUsesAJoinTableAndIsSymmetric
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    NSManagedObject *grace = [self insertPersonNamed:@"Grace" age:45];

    [ada setValue:[NSSet setWithObject:grace] forKey:@"friends"];

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *people = [self fetchPeopleWithPredicate:nil
                                     sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]
                                             context:reopened];

    NSManagedObject *readAda = [people firstObject];
    NSManagedObject *readGrace = [people lastObject];

    XCTAssertEqualObjects([[[readAda valueForKey:@"friends"] anyObject] valueForKey:@"name"], @"Grace");
    XCTAssertEqualObjects([[[readGrace valueForKey:@"friendOf"] anyObject] valueForKey:@"name"], @"Ada");
}

- (void)testDeletingAnObjectRemovesItsJoinRows
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    NSManagedObject *grace = [self insertPersonNamed:@"Grace" age:45];

    [ada setValue:[NSSet setWithObject:grace] forKey:@"friends"];
    if (![self save]) return;

    [self.context deleteObject:grace];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *read = [[self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened] firstObject];

    XCTAssertEqualObjects([read valueForKey:@"name"], @"Ada");
    XCTAssertEqual([[read valueForKey:@"friends"] count], (NSUInteger)0);
}

/* -- object IDs ------------------------------------------------------- */

- (void)testPermanentIDsAreUniqueAndStable
{
    if (![self databaseAvailable]) return;

    NSMutableArray *people = [NSMutableArray array];

    for (int i = 0; i < 10; i++)
        [people addObject:[self insertPersonNamed:[NSString stringWithFormat:@"Person %d", i] age:i]];

    NSError *error = nil;
    XCTAssertTrue([self.context obtainPermanentIDsForObjects:people error:&error],
                  @"obtainPermanentIDs failed: %@", error);

    NSMutableSet *objectIDs = [NSMutableSet set];

    for (NSManagedObject *person in people) {
        XCTAssertFalse([[person objectID] isTemporaryID]);
        [objectIDs addObject:[person objectID]];
    }

    XCTAssertEqual([objectIDs count], (NSUInteger)10);

    if (![self save]) return;

    NSManagedObjectID *first = [[people firstObject] objectID];
    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *again = [reopened objectWithID:first];

    XCTAssertEqualObjects([again valueForKey:@"name"], @"Person 0");
}

/* -- batch requests ---------------------------------------------------- */

- (void)testBatchInsertFromDictionaries
{
    if (![self databaseAvailable]) return;

    NSBatchInsertRequest *request =
        [[NSBatchInsertRequest alloc] initWithEntityName:@"Person"
                                                 objects:@[ @{ @"name" : @"Ada", @"age" : @36 },
                                                            @{ @"name" : @"Grace", @"age" : @45 } ]];
    [request setResultType:NSBatchInsertRequestResultTypeCount];

    NSError *error = nil;
    NSBatchInsertResult *result = (NSBatchInsertResult *)[self.context executeRequest:request error:&error];

    XCTAssertNotNil(result, @"batch insert failed: %@", error);
    XCTAssertEqualObjects([result result], @2);
    XCTAssertEqual([result resultType], NSBatchInsertRequestResultTypeCount);

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *people = [self fetchPeopleWithPredicate:nil
                                     sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]
                                             context:reopened];

    XCTAssertEqual([people count], (NSUInteger)2);
    XCTAssertEqualObjects([[people firstObject] valueForKey:@"name"], @"Ada");
    XCTAssertEqualObjects([[people firstObject] valueForKey:@"age"], @36);
}

- (void)testBatchInsertWithDictionaryHandlerReturningObjectIDs
{
    if (![self databaseAvailable]) return;

    __block NSUInteger produced = 0;
    NSBatchInsertRequest *request =
        [[NSBatchInsertRequest alloc] initWithEntityName:@"Person"
                                       dictionaryHandler:^BOOL(NSMutableDictionary *row) {
            if (produced == 3)
                return YES;   /* done; this dictionary is not inserted */
            row[@"name"] = [NSString stringWithFormat:@"Person %lu", (unsigned long)produced];
            row[@"age"] = @(produced);
            produced++;
            return NO;
        }];
    [request setResultType:NSBatchInsertRequestResultTypeObjectIDs];

    NSError *error = nil;
    NSBatchInsertResult *result = (NSBatchInsertResult *)[self.context executeRequest:request error:&error];

    XCTAssertNotNil(result, @"batch insert failed: %@", error);

    NSArray *objectIDs = [result result];

    XCTAssertEqual([objectIDs count], (NSUInteger)3);

    NSManagedObjectContext *reopened = [self newContext];

    XCTAssertEqual([[self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened] count],
                   (NSUInteger)3);
    XCTAssertEqualObjects([[reopened objectWithID:[objectIDs firstObject]] valueForKey:@"name"], @"Person 0");
}

- (void)testBatchUpdateAppliesOnlyToMatchingRows
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"alan" age:41];
    if (![self save]) return;

    NSBatchUpdateRequest *request = [[NSBatchUpdateRequest alloc] initWithEntityName:@"Person"];
    [request setPredicate:[NSPredicate predicateWithFormat:@"age > %d", 40]];
    [request setPropertiesToUpdate:@{ @"active" : @YES }];
    [request setResultType:NSUpdatedObjectsCountResultType];

    NSError *error = nil;
    NSBatchUpdateResult *result = (NSBatchUpdateResult *)[self.context executeRequest:request error:&error];

    XCTAssertNotNil(result, @"batch update failed: %@", error);
    XCTAssertEqualObjects([result result], @2);

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *active = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"active == YES"]
                                     sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]
                                             context:reopened];

    XCTAssertEqual([active count], (NSUInteger)2);
    XCTAssertEqualObjects([[active firstObject] valueForKey:@"name"], @"Grace");
}

- (void)testBatchUpdateCanSetAValueToNil
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    [ada setValue:[NSDate dateWithTimeIntervalSinceReferenceDate:1000] forKey:@"birthday"];
    if (![self save]) return;

    NSBatchUpdateRequest *request = [[NSBatchUpdateRequest alloc] initWithEntityName:@"Person"];
    [request setPropertiesToUpdate:@{ @"birthday" : [NSNull null] }];

    NSError *error = nil;
    XCTAssertNotNil([self.context executeRequest:request error:&error], @"batch update failed: %@", error);

    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *read = [[self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened] firstObject];

    XCTAssertNil([read valueForKey:@"birthday"]);
}

/* A relationship cannot be batch updated.  Apple rejects it before the
   request ever reaches a store, by raising NSInvalidArgumentException, so
   both a raise and a returned error count as rejection here. */
- (void)testBatchUpdateRejectsARelationshipKey
{
    if (![self databaseAvailable]) return;

    NSBatchUpdateRequest *request = [[NSBatchUpdateRequest alloc] initWithEntityName:@"Person"];
    [request setPropertiesToUpdate:@{ @"employer" : [NSNull null] }];

    NSError *error = nil;
    id result = nil;
    BOOL raised = NO;

    @try {
        result = [self.context executeRequest:request error:&error];
    } @catch (NSException *exception) {
        raised = YES;
    }

    XCTAssertTrue(raised || (result == nil && error != nil),
                  @"batch updating a relationship should have been rejected");
}

- (void)testBatchDeleteByPredicateReturnsObjectIDs
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"alan" age:41];
    if (![self save]) return;

    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"age > %d", 40]];

    NSBatchDeleteRequest *request = [[NSBatchDeleteRequest alloc] initWithFetchRequest:fetch];
    [request setResultType:NSBatchDeleteResultTypeObjectIDs];

    NSError *error = nil;
    NSBatchDeleteResult *result = (NSBatchDeleteResult *)[self.context executeRequest:request error:&error];

    XCTAssertNotNil(result, @"batch delete failed: %@", error);
    XCTAssertEqual([[result result] count], (NSUInteger)2);

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *left = [self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened];

    XCTAssertEqual([left count], (NSUInteger)1);
    XCTAssertEqualObjects([[left firstObject] valueForKey:@"name"], @"Ada");
}

/* -[NSBatchDeleteRequest initWithObjectIDs:] carries its list as a
   SELF IN <ids> predicate on its fetch request; the store translates that
   into a primary key list. */
- (void)testBatchDeleteByObjectIDs
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    NSManagedObject *grace = [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"alan" age:41];
    if (![self save]) return;

    NSBatchDeleteRequest *request =
        [[NSBatchDeleteRequest alloc] initWithObjectIDs:@[ [ada objectID], [grace objectID] ]];
    [request setResultType:NSBatchDeleteResultTypeCount];

    NSError *error = nil;
    NSBatchDeleteResult *result = (NSBatchDeleteResult *)[self.context executeRequest:request error:&error];

    XCTAssertNotNil(result, @"batch delete failed: %@", error);
    XCTAssertEqualObjects([result result], @2);

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *left = [self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened];

    XCTAssertEqual([left count], (NSUInteger)1);
    XCTAssertEqualObjects([[left firstObject] valueForKey:@"name"], @"alan");
}

/* A deleted row must not leave rows behind in a join table. */
- (void)testBatchDeleteRemovesJoinRows
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    NSManagedObject *grace = [self insertPersonNamed:@"Grace" age:45];

    [ada setValue:[NSSet setWithObject:grace] forKey:@"friends"];
    if (![self save]) return;

    NSBatchDeleteRequest *request = [[NSBatchDeleteRequest alloc] initWithObjectIDs:@[ [grace objectID] ]];

    NSError *error = nil;
    XCTAssertNotNil([self.context executeRequest:request error:&error], @"batch delete failed: %@", error);

    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *read = [[self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened] firstObject];

    XCTAssertEqualObjects([read valueForKey:@"name"], @"Ada");
    XCTAssertEqual([[read valueForKey:@"friends"] count], (NSUInteger)0);
}

/* -- inheritance, configurations, object IDs --------------------------- */

- (void)testSubentityRowsShareTheRootTable
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    NSManagedObject *grace = [NSEntityDescription insertNewObjectForEntityForName:@"Manager"
                                                           inManagedObjectContext:self.context];
    [grace setValue:@"Grace" forKey:@"name"];
    [grace setValue:@45 forKey:@"age"];
    [grace setValue:@7 forKey:@"reports"];

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];

    /* A fetch of the parent entity includes subentities by default. */
    NSArray *people = [self fetchPeopleWithPredicate:nil
                                     sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]
                                             context:reopened];

    XCTAssertEqual([people count], (NSUInteger)2);
    XCTAssertEqualObjects([[[people lastObject] entity] name], @"Manager",
                          @"the row's own entity should come back, not the one fetched for");
    XCTAssertEqualObjects([[people lastObject] valueForKey:@"reports"], @7);

    /* ... and can be told not to. */
    NSFetchRequest *withoutSubentities = [[NSFetchRequest alloc] init];
    [withoutSubentities setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [withoutSubentities setIncludesSubentities:NO];

    NSError *error = nil;
    NSArray *plain = [reopened executeFetchRequest:withoutSubentities error:&error];

    XCTAssertEqual([plain count], (NSUInteger)1, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[plain firstObject] valueForKey:@"name"], @"Ada");

    /* A fetch of the subentity alone finds only it. */
    NSFetchRequest *managers = [[NSFetchRequest alloc] init];
    [managers setEntity:[[self.model entitiesByName] objectForKey:@"Manager"]];

    NSArray *found = [reopened executeFetchRequest:managers error:&error];

    XCTAssertEqual([found count], (NSUInteger)1, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[found firstObject] valueForKey:@"name"], @"Grace");
    XCTAssertEqualObjects([ada valueForKey:@"name"], @"Ada");
}

/* A relationship declared to the parent entity must fault in the row's own
   subentity - the case the Z_ENT column exists for. */
- (void)testRelationshipFaultResolvesTheConcreteSubentity
{
    if (![self databaseAvailable]) return;

    NSManagedObject *company = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                            inManagedObjectContext:self.context];
    [company setValue:@"Bletchley" forKey:@"name"];

    NSManagedObject *grace = [NSEntityDescription insertNewObjectForEntityForName:@"Manager"
                                                           inManagedObjectContext:self.context];
    [grace setValue:@"Grace" forKey:@"name"];
    [grace setValue:company forKey:@"employer"];

    if (![self save]) return;

    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Company"]];

    NSError *error = nil;
    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *read = [[reopened executeFetchRequest:fetch error:&error] firstObject];
    NSOrderedSet *employees = [read valueForKey:@"employees"];

    XCTAssertEqual([employees count], (NSUInteger)1, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[[employees firstObject] entity] name], @"Manager");
}

/* The indexes Core Data's SQLite store would make, made on the server:
   join table, entity column, foreign key, and the model's fetch indexes -
   but not a fetch index that is only a to-one, whose foreign key is
   indexed already.  Where the server has partial indexes, byAdults is
   one. */
- (void)testTheSchemaHasTheModelsIndexes
{
    if (![self databaseAvailable]) return;

    NSPersistentStoreCoordinator *coordinator = [self.context persistentStoreCoordinator];
    id<CDSQLStoreCatalogue> store = (id<CDSQLStoreCatalogue>)[[coordinator persistentStores] firstObject];
    NSError *error = nil;
    id<CDSQLCatalogueRows> rows = [store execute:[store indexesInSchemaSQL] parameters:nil error:&error];
    NSMutableSet *names = [NSMutableSet set];

    XCTAssertNotNil(rows, @"%@", error);
    for (NSUInteger row = 0; row < [rows rowCount]; row++)
        [names addObject:[[rows stringAtRow:row column:0] lowercaseString]];

    for (NSString *name in @[ @"ZPERSON_ZEMPLOYER_INDEX", @"ZPERSON_Z_ENT_INDEX", @"Z_Person_byName", @"Z_Person_byAdults",
                              @"Z_Person_byEmployerAndName", @"Z_Manager_byReports" ])
        XCTAssertTrue([names containsObject:[name lowercaseString]], @"%@ in %@", name, names);
    XCTAssertFalse([names containsObject:@"z_person_byemployer"], @"the foreign key's index is that index");

    /* friends and friendOf share Z_3FRIENDOF, named by friendOf (the
       canonical side: "friendOf" sorts first), indexed on its second
       column - the same name whichever side the model's dictionary gives
       first. */
    XCTAssertTrue([names containsObject:@"z_3friendof_z_3friendof_index"], @"the friends join table's index in %@", names);
    XCTAssertFalse([names containsObject:@"z_3friendof_z_3friends_index"], @"one index on the join table, not one per side");

    /* Whichever side the schema code meets first, it takes the join from
       the same one: the dictionary's order is the stack's, not the model's. */
    NSEntityDescription *person = [[self.model entitiesByName] objectForKey:@"Person"];
    NSRelationshipDescription *friends = [[person relationshipsByName] objectForKey:@"friends"];
    NSRelationshipDescription *friendOf = [[person relationshipsByName] objectForKey:@"friendOf"];

    XCTAssertEqualObjects([[(id)store _canonicalJoinRelationship:friends] name], @"friendOf");
    XCTAssertEqualObjects([[(id)store _canonicalJoinRelationship:friendOf] name], @"friendOf");

    /* PostgreSQL's own words for it: descending, and only the adults. */
    if ([store supportsPartialIndexes]) {
        id<CDSQLCatalogueRows> definition = [store execute:@"SELECT indexdef FROM pg_indexes WHERE indexname = 'Z_Person_byAdults'"
                                                parameters:nil error:&error];
        NSString *sql = [definition rowCount] > 0 ? [definition stringAtRow:0 column:0] : nil;

        XCTAssertTrue([sql rangeOfString:@"DESC"].location != NSNotFound, @"%@", sql);
        XCTAssertTrue([sql rangeOfString:@"WHERE"].location != NSNotFound && [sql rangeOfString:@"17"].location != NSNotFound, @"%@", sql);
    }

    /* An index the server has is not made twice when the store is opened
       again (MySQL has no CREATE INDEX IF NOT EXISTS). */
    NSManagedObjectContext *again = [self newContext];

    XCTAssertNotNil([[again persistentStoreCoordinator] persistentStores].firstObject);
}

- (void)testConfigurationLimitsTheStoreToItsEntities
{
    if (![self databaseAvailable]) return;

    NSPersistentStoreCoordinator *coordinator =
        [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:self.model];
    NSError *error = nil;
    NSPersistentStore *store = [coordinator addPersistentStoreWithType:[self storeType]
                                                         configuration:@"PeopleOnly"
                                                                   URL:self.storeURL
                                                               options:self.storeOptions
                                                                 error:&error];

    XCTAssertNotNil(store, @"could not open a configured store: %@", error);

    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] init];
    [context setPersistentStoreCoordinator:coordinator];

    NSManagedObject *ada = [NSEntityDescription insertNewObjectForEntityForName:@"Person"
                                                         inManagedObjectContext:context];
    [ada setValue:@"Ada" forKey:@"name"];

    XCTAssertTrue([context save:&error], @"save failed: %@", error);

    NSArray *people = [self fetchPeopleWithPredicate:nil sortDescriptors:nil context:context];

    XCTAssertEqual([people count], (NSUInteger)1);

    /* An entity outside the configuration has no store: Core Data either
       refuses the fetch or answers nothing, depending on the framework. */
    NSFetchRequest *companies = [[NSFetchRequest alloc] init];
    [companies setEntity:[[self.model entitiesByName] objectForKey:@"Company"]];

    NSArray *found = nil;

    @try {
        found = [context executeFetchRequest:companies error:&error];
    } @catch (NSException *exception) {
        found = nil;
    }

    XCTAssertEqual([found count], (NSUInteger)0);
}

- (void)testObjectIDSurvivesAURIRoundTrip
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    NSURL *uri = [[ada objectID] URIRepresentation];

    XCTAssertNotNil(uri);

    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObjectID *recovered =
        [[reopened persistentStoreCoordinator] managedObjectIDForURIRepresentation:uri];

    XCTAssertNotNil(recovered, @"the coordinator could not read back %@", uri);
    XCTAssertEqualObjects([[recovered entity] name], @"Person");
    XCTAssertEqualObjects([[reopened objectWithID:recovered] valueForKey:@"name"], @"Ada");
}

/* Two processes opening the same new store race to create it; a server
   database has no file lock to hide that, so the store serializes creation
   with an advisory lock.  Threads stand in for the processes here. */
- (void)testConcurrentOpensCreateTheSchemaOnce
{
    if (![self databaseAvailable]) return;

    /* -setUp already created the schema, so this runs against one of its
       own that starts out empty. */
    NSString *schema = [NSString stringWithFormat:@"%@_race", self.storeOptions[[self schemaNameOptionKey]]];
    NSDictionary *options = @{ [self schemaNameOptionKey] : schema };

    NSUInteger const threadCount = 4;
    NSMutableArray *stores = [NSMutableArray array];
    NSMutableArray *failures = [NSMutableArray array];
    NSLock *lock = [[NSLock alloc] init];
    NSCondition *done = [[NSCondition alloc] init];
    __block NSUInteger finished = 0;

    for (NSUInteger i = 0; i < threadCount; i++) {
        [NSThread detachNewThreadWithBlock:^{
            @autoreleasepool {
                NSPersistentStoreCoordinator *coordinator =
                    [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:self.model];
                NSError *error = nil;
                NSPersistentStore *store = [coordinator addPersistentStoreWithType:[self storeType]
                                                                     configuration:nil
                                                                               URL:self.storeURL
                                                                           options:options
                                                                             error:&error];
                [lock lock];
                if (store != nil)
                    [stores addObject:store];
                else
                    [failures addObject:(error != nil ? error : (id)[NSNull null])];
                [lock unlock];

                [done lock];
                finished++;
                [done signal];
                [done unlock];
            }
        }];
    }

    [done lock];
    while (finished < threadCount)
        [done waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:30.0]];
    [done unlock];

    XCTAssertEqual([failures count], (NSUInteger)0, @"a concurrent open failed: %@", [failures firstObject]);
    XCTAssertEqual([stores count], threadCount);

    /* Every one of them agrees on the same store, which is only true if the
       schema was created once. */
    NSString *uuid = [[[stores firstObject] metadata] objectForKey:NSStoreUUIDKey];

    XCTAssertNotNil(uuid);
    for (NSPersistentStore *store in stores)
        XCTAssertEqualObjects([[store metadata] objectForKey:NSStoreUUIDKey], uuid);

    NSError *error = nil;
    [[self storeClass] destroyStoreAtURL:self.storeURL options:options error:&error];
}

/* -- schema migration -------------------------------------------------- */

/* A deliberately small model, built in two versions so that a migration has
   something to do.  v2 adds an attribute and an entity, renames an
   attribute (keeping its data), drops one, and widens another. */
static NSManagedObjectModel *CDMigrationModel(BOOL second)
{
    NSEntityDescription *note = [[NSEntityDescription alloc] init];
    [note setName:@"Note"];
    [note setManagedObjectClassName:@"NSManagedObject"];

    NSMutableArray *properties = [NSMutableArray array];

    NSAttributeDescription *text = [[NSAttributeDescription alloc] init];
    [text setName:@"text"];
    [text setAttributeType:NSStringAttributeType];
    [text setOptional:YES];
    [properties addObject:text];

    NSAttributeDescription *count = [[NSAttributeDescription alloc] init];
    [count setName:second ? @"tally" : @"count"];       /* renamed in v2 */
    if (second)
        [count setRenamingIdentifier:@"count"];
    [count setAttributeType:second ? NSInteger64AttributeType   /* widened */
                                   : NSInteger16AttributeType];
    [count setOptional:YES];
    [properties addObject:count];

    if (!second) {
        NSAttributeDescription *scratch = [[NSAttributeDescription alloc] init];
        [scratch setName:@"scratch"];                    /* dropped in v2 */
        [scratch setAttributeType:NSStringAttributeType];
        [scratch setOptional:YES];
        [properties addObject:scratch];
    }
    else {
        NSAttributeDescription *added = [[NSAttributeDescription alloc] init];
        [added setName:@"added"];                        /* new in v2 */
        [added setAttributeType:NSStringAttributeType];
        [added setOptional:YES];
        [properties addObject:added];

        /* New in v2 with a default each: the rows there take it. */
        NSAttributeDescription *flagged = [[NSAttributeDescription alloc] init];
        [flagged setName:@"flagged"];
        [flagged setAttributeType:NSBooleanAttributeType];
        [flagged setOptional:YES];
        [flagged setDefaultValue:@NO];
        NSAttributeDescription *priority = [[NSAttributeDescription alloc] init];
        [priority setName:@"priority"];
        [priority setAttributeType:NSInteger32AttributeType];
        [priority setOptional:YES];
        [priority setDefaultValue:@3];
        NSAttributeDescription *state = [[NSAttributeDescription alloc] init];
        [state setName:@"state"];
        [state setAttributeType:NSStringAttributeType];
        [state setOptional:YES];
        [state setDefaultValue:@"Draft"];
        [properties addObjectsFromArray:@[ flagged, priority, state ]];
    }

    [note setProperties:properties];

    NSMutableArray *entities = [NSMutableArray arrayWithObject:note];

    if (second) {
        NSEntityDescription *tag = [[NSEntityDescription alloc] init];   /* new entity */
        [tag setName:@"Tag"];
        [tag setManagedObjectClassName:@"NSManagedObject"];

        NSAttributeDescription *label = [[NSAttributeDescription alloc] init];
        [label setName:@"label"];
        [label setAttributeType:NSStringAttributeType];
        [label setOptional:YES];

        [tag setProperties:@[ label ]];
        [entities addObject:tag];
    }

    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:entities];

    return model;
}

/* A store whose root entity gets a parent: v1 has Vehicle a root (a name,
   a VIN) and Record a root with FillUp under it, each record of a vehicle;
   v2 adds Asset above Vehicle, the name moved up to it, each record of an
   asset. */
static NSAttributeDescription *CDReparentAttribute(NSString *name, NSAttributeType type)
{
    NSAttributeDescription *attribute = [[NSAttributeDescription alloc] init];
    [attribute setName:name];
    [attribute setAttributeType:type];
    [attribute setOptional:YES];
    return attribute;
}

static NSManagedObjectModel *CDReparentModel(BOOL withAsset)
{
    NSEntityDescription *asset = nil, *vehicle = [[NSEntityDescription alloc] init];
    NSEntityDescription *record = [[NSEntityDescription alloc] init], *fillUp = [[NSEntityDescription alloc] init];
    [vehicle setName:@"Vehicle"];
    [record setName:@"Record"];
    [fillUp setName:@"FillUp"];
    NSRelationshipDescription *of = [[NSRelationshipDescription alloc] init], *records = [[NSRelationshipDescription alloc] init];
    [of setName:@"vehicle"];
    [of setMaxCount:1];
    [of setOptional:YES];
    [records setName:@"records"];
    [records setMaxCount:0];
    [records setOptional:YES];
    [of setInverseRelationship:records];
    [records setInverseRelationship:of];
    NSEntityDescription *owner = vehicle;
    if (withAsset) {
        asset = [[NSEntityDescription alloc] init];
        [asset setName:@"Asset"];
        [asset setProperties:@[ CDReparentAttribute(@"name", NSStringAttributeType), records ]];
        [vehicle setProperties:@[ CDReparentAttribute(@"vin", NSStringAttributeType) ]];
        [asset setSubentities:@[ vehicle ]];
        owner = asset;
    } else {
        [vehicle setProperties:@[ CDReparentAttribute(@"name", NSStringAttributeType), CDReparentAttribute(@"vin", NSStringAttributeType),
                                  records ]];
    }
    [of setDestinationEntity:owner];
    [records setDestinationEntity:record];
    [record setProperties:@[ CDReparentAttribute(@"note", NSStringAttributeType), of ]];
    [fillUp setProperties:@[ CDReparentAttribute(@"litres", NSDoubleAttributeType) ]];
    [record setSubentities:@[ fillUp ]];
    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:withAsset ? @[ asset, vehicle, record, fillUp ] : @[ vehicle, record, fillUp ]];
    return model;
}

/* Two vehicles, a record of the first, a fill-up of each. */
static void CDReparentPopulate(NSManagedObjectContext *context)
{
    NSManagedObject *golf = [NSEntityDescription insertNewObjectForEntityForName:@"Vehicle" inManagedObjectContext:context];
    NSManagedObject *octavia = [NSEntityDescription insertNewObjectForEntityForName:@"Vehicle" inManagedObjectContext:context];
    [golf setValue:@"Golf" forKey:@"name"];
    [golf setValue:@"WVW1" forKey:@"vin"];
    [octavia setValue:@"Octavia" forKey:@"name"];
    [octavia setValue:@"TMB2" forKey:@"vin"];
    NSManagedObject *note = [NSEntityDescription insertNewObjectForEntityForName:@"Record" inManagedObjectContext:context];
    [note setValue:@"bought" forKey:@"note"];
    [note setValue:golf forKey:@"vehicle"];
    NSManagedObject *first = [NSEntityDescription insertNewObjectForEntityForName:@"FillUp" inManagedObjectContext:context];
    [first setValue:@40.0 forKey:@"litres"];
    [first setValue:golf forKey:@"vehicle"];
    NSManagedObject *second = [NSEntityDescription insertNewObjectForEntityForName:@"FillUp" inManagedObjectContext:context];
    [second setValue:@35.0 forKey:@"litres"];
    [second setValue:octavia forKey:@"vehicle"];
}

/* What the migrated store holds: each vehicle once, an asset, its name
   and VIN kept; each record once, of its vehicle; a new vehicle saved,
   its key one the hierarchy has not used. */
static void CDReparentCheck(XCTestCase *self, NSManagedObjectContext *context)
{
    NSError *error = nil;
    NSArray *assets = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Asset"] error:&error];
    NSArray *vehicles = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Vehicle"] error:&error];
    NSArray *records = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Record"] error:&error];
    NSArray *fillUps = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"FillUp"] error:&error];
    XCTAssertEqual([assets count], (NSUInteger)2, @"%@", error);
    XCTAssertEqual([vehicles count], (NSUInteger)2, @"%@", error);
    XCTAssertEqual([records count], (NSUInteger)3, @"%@", error);
    XCTAssertEqual([fillUps count], (NSUInteger)2, @"%@", error);
    NSMutableDictionary *vins = [NSMutableDictionary dictionary];
    for (NSManagedObject *each in vehicles) if ([each valueForKey:@"name"]) vins[[each valueForKey:@"name"]] = [each valueForKey:@"vin"] ?: @"";
    XCTAssertEqualObjects(vins, (@{ @"Golf" : @"WVW1", @"Octavia" : @"TMB2" }));
    NSMutableArray *of = [NSMutableArray array];
    for (NSManagedObject *each in records) [of addObject:[NSString stringWithFormat:@"%@ %@", [[each entity] name], [each valueForKeyPath:@"vehicle.name"]]];
    [of sortUsingSelector:@selector(compare:)];
    XCTAssertEqualObjects(of, (@[ @"FillUp Golf", @"FillUp Octavia", @"Record Golf" ]));
    NSManagedObject *polo = [NSEntityDescription insertNewObjectForEntityForName:@"Vehicle" inManagedObjectContext:context];
    [polo setValue:@"Polo" forKey:@"name"];
    XCTAssertTrue([context save:&error], @"a new vehicle not saved: %@", error);
    NSUInteger after = [[context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Asset"] error:&error] count];
    XCTAssertEqual(after, (NSUInteger)3, @"%@", error);
}

/* Two roots given a parent that has rows of its own: v1 has Asset,
   Vehicle and Building roots, each numbering its rows from 1; Record of a
   vehicle, Tag on vehicles (many-to-many), a building nearest a vehicle.
   v2 puts Vehicle and Building under Asset, their names moved up to it. */
static NSRelationshipDescription *CDRegroupRelationship(NSString *name, BOOL toMany)
{
    NSRelationshipDescription *relationship = [[NSRelationshipDescription alloc] init];
    [relationship setName:name];
    [relationship setMaxCount:toMany ? 0 : 1];
    [relationship setOptional:YES];
    return relationship;
}

static void CDRegroupPair(NSRelationshipDescription *one, NSRelationshipDescription *other)
{
    [one setInverseRelationship:other];
    [other setInverseRelationship:one];
}

static NSManagedObjectModel *CDRegroupModel(BOOL regrouped)
{
    NSEntityDescription *asset = [[NSEntityDescription alloc] init], *vehicle = [[NSEntityDescription alloc] init];
    NSEntityDescription *building = [[NSEntityDescription alloc] init], *record = [[NSEntityDescription alloc] init];
    NSEntityDescription *tag = [[NSEntityDescription alloc] init];
    [asset setName:@"Asset"];
    [vehicle setName:@"Vehicle"];
    [building setName:@"Building"];
    [record setName:@"Record"];
    [tag setName:@"Tag"];

    NSRelationshipDescription *records = CDRegroupRelationship(@"records", YES), *of = CDRegroupRelationship(@"vehicle", NO);
    NSRelationshipDescription *tags = CDRegroupRelationship(@"tags", YES), *tagged = CDRegroupRelationship(@"vehicles", YES);
    NSRelationshipDescription *nearest = CDRegroupRelationship(@"nearest", NO), *near = CDRegroupRelationship(@"buildings", YES);
    CDRegroupPair(records, of);
    CDRegroupPair(tags, tagged);
    CDRegroupPair(nearest, near);
    [records setDestinationEntity:record];
    [of setDestinationEntity:vehicle];
    [tags setDestinationEntity:tag];
    [tagged setDestinationEntity:vehicle];
    [nearest setDestinationEntity:vehicle];
    [near setDestinationEntity:building];

    NSArray *vehicleProperties = @[ CDReparentAttribute(@"vin", NSStringAttributeType), records, tags, near ];
    if (regrouped) {
        [asset setProperties:@[ CDReparentAttribute(@"name", NSStringAttributeType) ]];
        [vehicle setProperties:vehicleProperties];
        [building setProperties:@[ nearest ]];
        [asset setSubentities:@[ vehicle, building ]];
    } else {
        [asset setProperties:@[ CDReparentAttribute(@"name", NSStringAttributeType) ]];
        [vehicle setProperties:[@[ CDReparentAttribute(@"name", NSStringAttributeType) ] arrayByAddingObjectsFromArray:vehicleProperties]];
        [building setProperties:@[ CDReparentAttribute(@"name", NSStringAttributeType), nearest ]];
    }
    [record setProperties:@[ CDReparentAttribute(@"note", NSStringAttributeType), of ]];
    [tag setProperties:@[ CDReparentAttribute(@"label", NSStringAttributeType), tagged ]];

    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ asset, vehicle, building, record, tag ]];
    return model;
}

static NSManagedObject *CDRegroupInsert(NSManagedObjectContext *context, NSString *entity, NSString *key, NSString *value)
{
    NSManagedObject *object = [NSEntityDescription insertNewObjectForEntityForName:entity inManagedObjectContext:context];
    [object setValue:value forKey:key];
    return object;
}

static NSManagedObject *CDRegroupNamed(NSManagedObjectContext *context, NSString *entity, NSString *key, NSString *value)
{
    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:entity];
    [request setPredicate:[NSPredicate predicateWithFormat:@"%K == %@", key, value]];
    return [[context executeFetchRequest:request error:NULL] firstObject];
}

/* The names of objects, an array or a set. */
static NSSet *CDRegroupNames(id objects)
{
    id names = [objects valueForKey:@"name"];
    return [names isKindOfClass:[NSSet class]] ? names : [NSSet setWithArray:names];
}

/* A root put under a parent that has rows, a relationship to it pointed
   at the parent now: v1 has Asset and Vehicle roots and Record of a
   vehicle; v2 puts Vehicle under Asset and makes Record of an asset. */
static NSManagedObjectModel *CDRepointModel(BOOL repointed)
{
    NSEntityDescription *asset = [[NSEntityDescription alloc] init], *vehicle = [[NSEntityDescription alloc] init];
    NSEntityDescription *record = [[NSEntityDescription alloc] init];
    [asset setName:@"Asset"];
    [vehicle setName:@"Vehicle"];
    [record setName:@"Record"];

    NSRelationshipDescription *records = CDRegroupRelationship(@"records", YES), *of = CDRegroupRelationship(@"vehicle", NO);
    CDRegroupPair(records, of);
    [records setDestinationEntity:record];
    [record setProperties:@[ CDReparentAttribute(@"note", NSStringAttributeType), of ]];
    if (repointed) {
        [asset setProperties:@[ CDReparentAttribute(@"name", NSStringAttributeType), records ]];
        [vehicle setProperties:@[ CDReparentAttribute(@"vin", NSStringAttributeType) ]];
        [asset setSubentities:@[ vehicle ]];
        [of setDestinationEntity:asset];
    } else {
        [asset setProperties:@[ CDReparentAttribute(@"name", NSStringAttributeType) ]];
        [vehicle setProperties:@[ CDReparentAttribute(@"name", NSStringAttributeType), CDReparentAttribute(@"vin", NSStringAttributeType), records ]];
        [of setDestinationEntity:vehicle];
    }

    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ asset, vehicle, record ]];
    return model;
}

- (NSManagedObjectContext *)contextForMigrationModel:(NSManagedObjectModel *)model
                                             options:(NSDictionary *)options
                                               error:(NSError **)error
{
    NSPersistentStoreCoordinator *coordinator =
        [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    NSMutableDictionary *storeOptions = [options mutableCopy];

    storeOptions[[self schemaNameOptionKey]] =
        [NSString stringWithFormat:@"%@_mig", self.storeOptions[[self schemaNameOptionKey]]];

    if ([coordinator addPersistentStoreWithType:[self storeType]
                                  configuration:nil
                                            URL:self.storeURL
                                        options:storeOptions
                                          error:error] == nil)
        return nil;

    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] init];
    [context setPersistentStoreCoordinator:coordinator];

    return context;
}

- (void)destroyMigrationSchema
{
    NSString *schema = [NSString stringWithFormat:@"%@_mig", self.storeOptions[[self schemaNameOptionKey]]];
    NSError *error = nil;

    [[self storeClass] destroyStoreAtURL:self.storeURL
                                    options:@{ [self schemaNameOptionKey] : schema }
                                      error:&error];
}

- (void)testSchemaMigrationKeepsDataAndFollowsTheModel
{
    if (![self databaseAvailable]) return;

    NSError *error = nil;
    NSManagedObjectContext *first = [self contextForMigrationModel:CDMigrationModel(NO) options:@{} error:&error];

    XCTAssertNotNil(first, @"could not create the v1 store: %@", error);

    NSManagedObject *note = [NSEntityDescription insertNewObjectForEntityForName:@"Note"
                                                          inManagedObjectContext:first];
    [note setValue:@"remember" forKey:@"text"];
    [note setValue:@7 forKey:@"count"];
    [note setValue:@"junk" forKey:@"scratch"];

    XCTAssertTrue([first save:&error], @"save failed: %@", error);

    /* Reopening with the newer model, asking for the schema to follow. */
    NSManagedObjectContext *second =
        [self contextForMigrationModel:CDMigrationModel(YES)
                               options:@{ [self migrateSchemaOptionKey] : @YES,
                                          NSIgnorePersistentStoreVersioningOption : @YES }
                                 error:&error];

    XCTAssertNotNil(second, @"migration failed: %@", error);

    NSFetchRequest *notes = [[NSFetchRequest alloc] init];
    [notes setEntity:[[[second persistentStoreCoordinator] managedObjectModel] entitiesByName][@"Note"]];

    NSArray *found = [second executeFetchRequest:notes error:&error];

    XCTAssertEqual([found count], (NSUInteger)1, @"fetch after migration failed: %@", error);

    NSManagedObject *migrated = [found firstObject];

    XCTAssertEqualObjects([migrated valueForKey:@"text"], @"remember", @"an untouched attribute should survive");
    XCTAssertEqualObjects([migrated valueForKey:@"tally"], @7, @"a renamed attribute should keep its value");
    XCTAssertNil([migrated valueForKey:@"added"], @"a new attribute starts empty");
    /* As Apple's lightweight migration gives a row there already: a new
       attribute's default value. */
    XCTAssertEqualObjects([migrated valueForKey:@"flagged"], @NO, @"a new Boolean of default NO");
    XCTAssertEqualObjects([migrated valueForKey:@"priority"], @3, @"a new integer of default 3");
    XCTAssertEqualObjects([migrated valueForKey:@"state"], @"Draft", @"a new string of default Draft");

    /* The new entity works, which means its table and bookkeeping row are
       both there. */
    NSManagedObject *tag = [NSEntityDescription insertNewObjectForEntityForName:@"Tag"
                                                         inManagedObjectContext:second];
    [tag setValue:@"urgent" forKey:@"label"];

    XCTAssertTrue([second save:&error], @"saving the new entity failed: %@", error);

    /* Writing the widened attribute with a value the old type could not
       hold proves the column really changed. */
    [migrated setValue:@70000 forKey:@"tally"];
    XCTAssertTrue([second save:&error], @"saving a widened value failed: %@", error);

    NSManagedObjectContext *third =
        [self contextForMigrationModel:CDMigrationModel(YES) options:@{} error:&error];

    XCTAssertNotNil(third, @"reopening the migrated store failed: %@", error);

    found = [third executeFetchRequest:notes error:&error];
    XCTAssertEqualObjects([[found firstObject] valueForKey:@"tally"], @70000);

    [self destroyMigrationSchema];
}

/* A root entity given a parent (Asset added above Vehicle), migrated in
   place: its rows move into the new root's table, every one kept once,
   and new objects of the hierarchy get keys of their own. */
- (void)testANewParentEntityKeepsItsRows
{
    if (![self databaseAvailable]) return;

    NSError *error = nil;
    NSManagedObjectContext *first = [self contextForMigrationModel:CDReparentModel(NO) options:@{} error:&error];

    XCTAssertNotNil(first, @"could not create the v1 store: %@", error);
    CDReparentPopulate(first);
    XCTAssertTrue([first save:&error], @"save failed: %@", error);

    NSManagedObjectContext *second =
        [self contextForMigrationModel:CDReparentModel(YES)
                               options:@{ [self migrateSchemaOptionKey] : @YES,
                                          NSIgnorePersistentStoreVersioningOption : @YES }
                                 error:&error];

    XCTAssertNotNil(second, @"migration failed: %@", error);
    if (second)
        CDReparentCheck(self, second);

    [self destroyMigrationSchema];
}

/* Two roots put under a parent that has rows of its own, migrated in
   place: their keys clash with the parent's and each other's, so they are
   renumbered past them, and every key naming them with them - a to-one
   from another root, the join rows of a many-to-many, a to-one from one of
   them to the other.  Every object is kept once, related as it was, and a
   new one of the hierarchy saves. */
/* Item, its subentities Gadget and Widget; v2 gives Item a Boolean of
   default YES, which all three have, and Gadget alone an integer of
   default 5. */
static NSManagedObjectModel *CDDefaultsModel(BOOL second)
{
    NSAttributeDescription *name = [[NSAttributeDescription alloc] init];
    [name setName:@"name"];
    [name setAttributeType:NSStringAttributeType];
    [name setOptional:YES];
    NSMutableArray *itemProperties = [NSMutableArray arrayWithObject:name];
    NSMutableArray *gadgetProperties = [NSMutableArray array];

    if (second) {
        NSAttributeDescription *flagged = [[NSAttributeDescription alloc] init];
        [flagged setName:@"flagged"];
        [flagged setAttributeType:NSBooleanAttributeType];
        [flagged setOptional:YES];
        [flagged setDefaultValue:@YES];
        [itemProperties addObject:flagged];
        NSAttributeDescription *level = [[NSAttributeDescription alloc] init];
        [level setName:@"level"];
        [level setAttributeType:NSInteger16AttributeType];
        [level setOptional:YES];
        [level setDefaultValue:@5];
        [gadgetProperties addObject:level];
    }

    NSEntityDescription *item = [[NSEntityDescription alloc] init];
    NSEntityDescription *gadget = [[NSEntityDescription alloc] init];
    NSEntityDescription *widget = [[NSEntityDescription alloc] init];
    [item setName:@"Item"];
    [item setManagedObjectClassName:@"NSManagedObject"];
    [item setProperties:itemProperties];
    [gadget setName:@"Gadget"];
    [gadget setManagedObjectClassName:@"NSManagedObject"];
    [gadget setProperties:gadgetProperties];
    [widget setName:@"Widget"];
    [widget setManagedObjectClassName:@"NSManagedObject"];
    [item setSubentities:@[ gadget, widget ]];

    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ item, gadget, widget ]];
    return model;
}

/* A new attribute's default is given to the rows of its entity and its
   subentities, and only theirs: a sibling without the attribute keeps
   NULL in its column. */
- (void)testANewAttributesDefaultReachesItsSubentitiesRows
{
    if (![self databaseAvailable]) return;
    [self destroyMigrationSchema];

    NSError *error = nil;
    NSManagedObjectContext *first = [self contextForMigrationModel:CDDefaultsModel(NO) options:@{} error:&error];
    XCTAssertNotNil(first, @"could not create the v1 store: %@", error);
    for (NSString *entity in @[ @"Item", @"Gadget", @"Widget" ])
        CDRegroupInsert(first, entity, @"name", [entity lowercaseString]);
    XCTAssertTrue([first save:&error], @"save failed: %@", error);
    first = nil;

    NSManagedObjectContext *second =
        [self contextForMigrationModel:CDDefaultsModel(YES)
                               options:@{ [self migrateSchemaOptionKey] : @YES,
                                          NSIgnorePersistentStoreVersioningOption : @YES }
                                 error:&error];
    XCTAssertNotNil(second, @"migration failed: %@", error);
    if (second) {
        for (NSString *entity in @[ @"Item", @"Gadget", @"Widget" ])
            XCTAssertEqualObjects([CDRegroupNamed(second, entity, @"name", [entity lowercaseString]) valueForKey:@"flagged"], @YES, @"%@", entity);
        XCTAssertEqualObjects([CDRegroupNamed(second, @"Gadget", @"name", @"gadget") valueForKey:@"level"], @5);

        id<CDSQLStoreCatalogue> store = (id)[[[second persistentStoreCoordinator] persistentStores] firstObject];
        id<CDSQLCatalogueRows> rows = [store execute:@"SELECT \"ZLEVEL\" FROM \"ZITEM\" WHERE \"ZNAME\" = $1" parameters:@[ @"widget" ] error:&error];
        XCTAssertEqual([rows rowCount], (NSUInteger)1, @"%@", error);
        if ([rows rowCount] == 1)
            XCTAssertTrue([rows isNullAtRow:0 column:0], @"the widget, which has no level, has one: %@", [rows stringAtRow:0 column:0]);
    }
    [self destroyMigrationSchema];
}

- (void)testRootsGivenAParentWithRowsAreRenumbered
{
    if (![self databaseAvailable]) return;

    NSError *error = nil;
    NSManagedObjectContext *first = [self contextForMigrationModel:CDRegroupModel(NO) options:@{} error:&error];

    XCTAssertNotNil(first, @"could not create the v1 store: %@", error);
    CDRegroupInsert(first, @"Asset", @"name", @"Depot");
    NSManagedObject *golf = CDRegroupInsert(first, @"Vehicle", @"name", @"Golf");
    NSManagedObject *octavia = CDRegroupInsert(first, @"Vehicle", @"name", @"Octavia");
    NSManagedObject *garage = CDRegroupInsert(first, @"Building", @"name", @"Garage");
    NSManagedObject *bought = CDRegroupInsert(first, @"Record", @"note", @"bought");
    NSManagedObject *red = CDRegroupInsert(first, @"Tag", @"label", @"red");
    NSManagedObject *estate = CDRegroupInsert(first, @"Tag", @"label", @"estate");
    [garage setValue:octavia forKey:@"nearest"];
    [bought setValue:golf forKey:@"vehicle"];
    [red setValue:[NSSet setWithObjects:golf, octavia, nil] forKey:@"vehicles"];
    [estate setValue:[NSSet setWithObject:octavia] forKey:@"vehicles"];
    XCTAssertTrue([first save:&error], @"save failed: %@", error);

    NSManagedObjectContext *second =
        [self contextForMigrationModel:CDRegroupModel(YES)
                               options:@{ [self migrateSchemaOptionKey] : @YES,
                                          NSIgnorePersistentStoreVersioningOption : @YES }
                                 error:&error];

    XCTAssertNotNil(second, @"migration failed: %@", error);
    if (second) {
        NSArray *assets = [second executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Asset"] error:&error];
        XCTAssertEqualObjects(CDRegroupNames(assets), ([NSSet setWithObjects:@"Depot", @"Golf", @"Octavia", @"Garage", nil]), @"%@", error);
        XCTAssertEqual([[NSSet setWithArray:[assets valueForKey:@"objectID"]] count], (NSUInteger)4, @"an object for each row");
        XCTAssertEqualObjects([[CDRegroupNamed(second, @"Building", @"name", @"Garage") valueForKey:@"nearest"] valueForKey:@"name"], @"Octavia");
        XCTAssertEqualObjects([[CDRegroupNamed(second, @"Record", @"note", @"bought") valueForKey:@"vehicle"] valueForKey:@"name"], @"Golf");
        XCTAssertEqualObjects(CDRegroupNames([CDRegroupNamed(second, @"Tag", @"label", @"red") valueForKey:@"vehicles"]),
                              ([NSSet setWithObjects:@"Golf", @"Octavia", nil]));
        XCTAssertEqualObjects(CDRegroupNames([CDRegroupNamed(second, @"Tag", @"label", @"estate") valueForKey:@"vehicles"]),
                              [NSSet setWithObject:@"Octavia"]);
        XCTAssertEqual([[CDRegroupNamed(second, @"Vehicle", @"name", @"Golf") valueForKey:@"tags"] count], (NSUInteger)1);

        CDRegroupInsert(second, @"Vehicle", @"name", @"Polo");
        XCTAssertTrue([second save:&error], @"a new vehicle not saved: %@", error);
        NSUInteger after = [[second executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Asset"] error:&error] count];
        XCTAssertEqual(after, (NSUInteger)5, @"%@", error);
    }

    [self destroyMigrationSchema];
}

/* The same, but Record's vehicle now points at the parent: its keys, once
   of vehicles, cannot be told from the parent's own keys, so the rows
   cannot be renumbered with them.  The migration is refused, naming the
   relationship, rather than leaving a record of the wrong asset; and the
   store is as it was. */
- (void)testARenumberingThatCannotBeFollowedIsRefused
{
    if (![self databaseAvailable]) return;

    NSError *error = nil;
    NSManagedObjectContext *first = [self contextForMigrationModel:CDRepointModel(NO) options:@{} error:&error];

    XCTAssertNotNil(first, @"could not create the v1 store: %@", error);
    CDRegroupInsert(first, @"Asset", @"name", @"Depot");
    NSManagedObject *golf = CDRegroupInsert(first, @"Vehicle", @"name", @"Golf");
    [CDRegroupInsert(first, @"Record", @"note", @"bought") setValue:golf forKey:@"vehicle"];
    XCTAssertTrue([first save:&error], @"save failed: %@", error);

    error = nil;
    NSManagedObjectContext *second =
        [self contextForMigrationModel:CDRepointModel(YES)
                               options:@{ [self migrateSchemaOptionKey] : @YES,
                                          NSIgnorePersistentStoreVersioningOption : @YES }
                                 error:&error];

    XCTAssertNil(second, @"migrated, records of the wrong asset");
    XCTAssertEqual([error code], (NSInteger)NSMigrationMissingMappingModelError, @"%@", error);
    XCTAssertTrue([[error localizedDescription] rangeOfString:@"Record.vehicle"].location != NSNotFound, @"%@", error);

    error = nil;
    NSManagedObjectContext *again = [self contextForMigrationModel:CDRepointModel(NO) options:@{} error:&error];
    XCTAssertNotNil(again, @"the store does not open as it was: %@", error);
    if (again)
        XCTAssertEqualObjects([[CDRegroupNamed(again, @"Record", @"note", @"bought") valueForKey:@"vehicle"] valueForKey:@"name"], @"Golf");

    [self destroyMigrationSchema];
}

- (void)testIncompatibleModelIsRefusedWithoutTheOption
{
    if (![self databaseAvailable]) return;

    NSError *error = nil;

    XCTAssertNotNil([self contextForMigrationModel:CDMigrationModel(NO) options:@{} error:&error],
                    @"could not create the v1 store: %@", error);

    error = nil;
    NSManagedObjectContext *second =
        [self contextForMigrationModel:CDMigrationModel(YES)
                               options:@{ NSIgnorePersistentStoreVersioningOption : @YES }
                                 error:&error];

    XCTAssertNil(second, @"an incompatible model should not have opened the store");
    XCTAssertEqual([error code], (NSInteger)NSPersistentStoreIncompatibleVersionHashError);

    [self destroyMigrationSchema];
}

/* Reopening with the same model must not decide anything needs doing. */
- (void)testUnchangedModelIsNotMigrated
{
    if (![self databaseAvailable]) return;

    NSError *error = nil;

    XCTAssertNotNil([self contextForMigrationModel:CDMigrationModel(NO) options:@{} error:&error],
                    @"could not create the v1 store: %@", error);

    error = nil;
    XCTAssertNotNil([self contextForMigrationModel:CDMigrationModel(NO) options:@{} error:&error],
                    @"reopening with the same model should just work: %@", error);

    [self destroyMigrationSchema];
}

/* -- connection robustness --------------------------------------------- */

- (void)testStoreRecoversFromADroppedConnection
{
    if (![self databaseAvailable]) return;

    NSManagedObjectContext *context = [self newContext];
    NSManagedObject *ada = [NSEntityDescription insertNewObjectForEntityForName:@"Person"
                                                         inManagedObjectContext:context];
    [ada setValue:@"Ada" forKey:@"name"];
    [ada setValue:@36 forKey:@"age"];

    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"save failed: %@", error);

    XCTAssertGreaterThan([self terminateOtherConnections], 0, @"nothing was disconnected");

    /* The store's connection is dead; the next statement finds out, and the
       store reconnects rather than failing. */
    NSArray *people = [self fetchPeopleWithPredicate:nil sortDescriptors:nil context:context];

    XCTAssertEqual([people count], (NSUInteger)1, @"the fetch after the drop should have succeeded");
    XCTAssertEqualObjects([[people firstObject] valueForKey:@"name"], @"Ada");

    /* And writing works again, on the new connection. */
    [[people firstObject] setValue:@37 forKey:@"age"];
    error = nil;
    XCTAssertTrue([context save:&error], @"the save after the drop failed: %@", error);

    NSManagedObjectContext *reopened = [self newContext];
    XCTAssertEqualObjects([[self personNamed:@"Ada" inContext:reopened] valueForKey:@"age"], @37);
}

/* The schema a store was confined to is session state, and does not survive
   a reset: if the store forgot to restore it, it would silently start
   reading the wrong tables. */
- (void)testSchemaSurvivesAReconnect
{
    if (![self databaseAvailable]) return;

    NSManagedObjectContext *context = [self newContext];

    [[NSEntityDescription insertNewObjectForEntityForName:@"Person" inManagedObjectContext:context]
        setValue:@"Ada" forKey:@"name"];

    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"save failed: %@", error);

    [self terminateOtherConnections];

    NSArray *people = [self fetchPeopleWithPredicate:nil sortDescriptors:nil context:context];

    XCTAssertEqual([people count], (NSUInteger)1);
    XCTAssertEqualObjects([[people firstObject] valueForKey:@"name"], @"Ada",
                          @"after reconnecting the store should still be reading its own schema");
}

/* A connection lost mid-transaction must not be papered over: replaying one
   statement of a save on a fresh connection would write a fragment of it. */
- (void)testWorkLostMidTransactionIsReportedRatherThanPartlyApplied
{
    if (![self databaseAvailable]) return;

    NSManagedObjectContext *context = [self newContext];

    for (int i = 0; i < 20; i++) {
        NSManagedObject *person = [NSEntityDescription insertNewObjectForEntityForName:@"Person"
                                                                inManagedObjectContext:context];
        [person setValue:[NSString stringWithFormat:@"Person %d", i] forKey:@"name"];
    }

    /* Cut the connection while the save is in flight.  The save either
       completes (it beat the axe) or fails - but it must not leave half of
       the objects behind.  A save cut off after its COMMIT reached the
       server, before the answer came back, reports a failure for a save
       that happened: the client cannot know, and the whole save is there. */
    dispatch_semaphore_t axed = dispatch_semaphore_create(0);
    [NSThread detachNewThreadWithBlock:^{
        @autoreleasepool {
            [NSThread sleepForTimeInterval:0.002];
            [self terminateOtherConnections];
            dispatch_semaphore_signal(axed);
        }
    }];

    NSError *error = nil;
    BOOL saved = [context save:&error];

    /* The axe fallen before the store is opened again: a save that beat it
       (a slower machine's) would otherwise have it cut the new connection,
       the one the result is read on. */
    dispatch_semaphore_wait(axed, DISPATCH_TIME_FOREVER);
    NSManagedObjectContext *reopened = [self newContext];
    NSUInteger count = [[self fetchPeopleWithPredicate:nil sortDescriptors:nil context:reopened] count];

    if (saved)
        XCTAssertEqual(count, (NSUInteger)20, @"a save that reported success must be all there");
    else
        XCTAssertTrue(count == 0 || count == 20, @"a save that failed must not have left a fragment behind (%lu of 20)", (unsigned long)count);
}

/* -- predicates across relationships ----------------------------------- */

/* Builds: Bletchley employs Ada and alan; Hut8 employs Grace. */
- (void)seedCompaniesAndStaff
{
    NSManagedObject *bletchley = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                               inManagedObjectContext:self.context];
    [bletchley setValue:@"Bletchley" forKey:@"name"];

    NSManagedObject *hut8 = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                          inManagedObjectContext:self.context];
    [hut8 setValue:@"Hut8" forKey:@"name"];

    [[self insertPersonNamed:@"Ada" age:36] setValue:bletchley forKey:@"employer"];
    [[self insertPersonNamed:@"alan" age:41] setValue:bletchley forKey:@"employer"];
    [[self insertPersonNamed:@"Grace" age:45] setValue:hut8 forKey:@"employer"];
}

- (void)testPredicateAcrossAToOneRelationship
{
    if (![self databaseAvailable]) return;

    [self seedCompaniesAndStaff];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];

    NSArray *atBletchley = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"employer.name == %@", @"Bletchley"]
                                          sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]
                                                  context:reopened];

    XCTAssertEqual([atBletchley count], (NSUInteger)2);
    XCTAssertEqualObjects([[atBletchley firstObject] valueForKey:@"name"], @"Ada");

    NSArray *beginning = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"employer.name BEGINSWITH %@", @"H"]
                                        sortDescriptors:nil context:reopened];

    XCTAssertEqual([beginning count], (NSUInteger)1);
    XCTAssertEqualObjects([[beginning firstObject] valueForKey:@"name"], @"Grace");
}

/* The limit is pushed into SQL only when the predicate is; if this fetch
   fell back to in-memory filtering the offset would be applied to a
   different set, so it doubles as a check that the clause really ran in the
   database. */
- (void)testCrossRelationshipPredicateIsCombinedWithLimitAndOffset
{
    if (![self databaseAvailable]) return;

    [self seedCompaniesAndStaff];
    if (![self save]) return;

    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"employer.name == %@", @"Bletchley"]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]];
    [fetch setFetchLimit:1];
    [fetch setFetchOffset:1];

    NSError *error = nil;
    NSManagedObjectContext *reopened = [self newContext];
    NSArray *page = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([page count], (NSUInteger)1, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[page firstObject] valueForKey:@"name"], @"alan");
}

- (void)testAnyAcrossAToManyRelationship
{
    if (![self databaseAvailable]) return;

    NSManagedObject *company = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                            inManagedObjectContext:self.context];
    [company setValue:@"Bletchley" forKey:@"name"];

    NSManagedObject *empty = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                          inManagedObjectContext:self.context];
    [empty setValue:@"Empty" forKey:@"name"];

    [[self insertPersonNamed:@"Ada" age:36] setValue:company forKey:@"employer"];
    [[self insertPersonNamed:@"alan" age:41] setValue:company forKey:@"employer"];

    if (![self save]) return;

    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Company"]];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"ANY employees.name == %@", @"Ada"]];

    NSError *error = nil;
    NSManagedObjectContext *reopened = [self newContext];
    NSArray *found = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([found count], (NSUInteger)1, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[found firstObject] valueForKey:@"name"], @"Bletchley");

    /* A company with nobody in it matches no ANY. */
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"ANY employees.age > %d", 100]];
    XCTAssertEqual([[reopened executeFetchRequest:fetch error:&error] count], (NSUInteger)0);
}

- (void)testAllAcrossAToManyRelationship
{
    if (![self databaseAvailable]) return;

    NSManagedObject *seniors = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                            inManagedObjectContext:self.context];
    [seniors setValue:@"Seniors" forKey:@"name"];

    NSManagedObject *mixed = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                          inManagedObjectContext:self.context];
    [mixed setValue:@"Mixed" forKey:@"name"];

    [[self insertPersonNamed:@"Grace" age:45] setValue:seniors forKey:@"employer"];
    [[self insertPersonNamed:@"alan" age:41] setValue:seniors forKey:@"employer"];
    [[self insertPersonNamed:@"Ada" age:36] setValue:mixed forKey:@"employer"];
    [[self insertPersonNamed:@"Joan" age:44] setValue:mixed forKey:@"employer"];

    if (![self save]) return;

    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Company"]];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"ALL employees.age > %d", 40]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]];

    NSError *error = nil;
    NSManagedObjectContext *reopened = [self newContext];
    NSArray *found = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([found count], (NSUInteger)1, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[found firstObject] valueForKey:@"name"], @"Seniors");
}

/* A row whose value is NULL fails the comparison, so ALL must not hold. */
- (void)testAllTreatsANullValueAsAFailure
{
    if (![self databaseAvailable]) return;

    NSManagedObject *company = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                            inManagedObjectContext:self.context];
    [company setValue:@"Bletchley" forKey:@"name"];

    [[self insertPersonNamed:@"Grace" age:45] setValue:company forKey:@"employer"];

    NSManagedObject *nameless = [NSEntityDescription insertNewObjectForEntityForName:@"Person"
                                                             inManagedObjectContext:self.context];
    [nameless setValue:company forKey:@"employer"];   /* age stays nil */

    if (![self save]) return;

    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Company"]];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"ALL employees.age > %d", 40]];

    NSError *error = nil;
    NSManagedObjectContext *reopened = [self newContext];

    XCTAssertEqual([[reopened executeFetchRequest:fetch error:&error] count], (NSUInteger)0,
                   @"fetch failed: %@", error);
}

- (void)testAnyAcrossAJoinTableRelationship
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    NSManagedObject *grace = [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"alan" age:41];

    [ada setValue:[NSSet setWithObject:grace] forKey:@"friends"];

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *found = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"ANY friends.name == %@", @"Grace"]
                                    sortDescriptors:nil
                                            context:reopened];

    XCTAssertEqual([found count], (NSUInteger)1);
    XCTAssertEqualObjects([[found firstObject] valueForKey:@"name"], @"Ada");
}

/* Two hops, and a predicate mixing a local column with one reached across a
   relationship. */
- (void)testPredicateAcrossTwoHopsAndCombinedWithALocalClause
{
    if (![self databaseAvailable]) return;

    [self seedCompaniesAndStaff];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *found = [self fetchPeopleWithPredicate:
                          [NSPredicate predicateWithFormat:@"employer.name == %@ AND age > %d", @"Bletchley", 40]
                                    sortDescriptors:nil
                                            context:reopened];

    XCTAssertEqual([found count], (NSUInteger)1);
    XCTAssertEqualObjects([[found firstObject] valueForKey:@"name"], @"alan");

    /* employer.employees walks a to-one and then a to-many. */
    NSArray *colleagues = [self fetchPeopleWithPredicate:
                               [NSPredicate predicateWithFormat:@"ANY employer.employees.name == %@", @"Grace"]
                                         sortDescriptors:nil
                                                 context:reopened];

    XCTAssertEqual([colleagues count], (NSUInteger)1);
    XCTAssertEqualObjects([[colleagues firstObject] valueForKey:@"name"], @"Grace");
}


/* -- query translation -------------------------------------------------- */

/* A predicate whose halves are not equally translatable used to translate
   as nothing at all: the fetch read the whole table and filtered in memory.
   What matters to a caller is that the answer is the same either way, which
   is what these pin down; the SQL itself is checked by hand against the
   server's statement log. */
- (void)testMixedPredicateAnswersTheSameAsItsParts
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    [ada setValue:[@"portrait" dataUsingEncoding:NSUTF8StringEncoding] forKey:@"picture"];
    [self insertPersonNamed:@"Grace" age:45];            /* no picture */
    [[self insertPersonNamed:@"alan" age:41] setValue:[@"snap" dataUsingEncoding:NSUTF8StringEncoding] forKey:@"picture"];

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];

    /* One half translates (age), the other is a binary column. */
    NSArray *both = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"age > %d AND picture != nil", 40]
                                   sortDescriptors:nil context:reopened];

    XCTAssertEqual([both count], (NSUInteger)1);
    XCTAssertEqualObjects([[both firstObject] valueForKey:@"name"], @"alan");

    /* And with a half that no store could translate - a block, which only
       the in-memory evaluator can run - the answer must still be right. */
    NSPredicate *mixedPredicate = [NSCompoundPredicate andPredicateWithSubpredicates:@[
        [NSPredicate predicateWithFormat:@"age > %d", 30],
        [self namedPredicate:@"Ada"] ]];
    NSArray *mixed = [self fetchPeopleWithPredicate:mixedPredicate sortDescriptors:nil context:reopened];

    XCTAssertEqual([mixed count], (NSUInteger)1);
    XCTAssertEqualObjects([[mixed firstObject] valueForKey:@"name"], @"Ada");
}

/* OR cannot be split: dropping a disjunct would narrow the result. */
- (void)testOrWithAnUntranslatableHalfStillAnswersCorrectly
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"alan" age:41];
    if (![self save]) return;

    NSPredicate *either = [NSCompoundPredicate orPredicateWithSubpredicates:@[
        [NSPredicate predicateWithFormat:@"age > %d", 44],
        [self namedPredicate:@"Ada"] ]];
    NSManagedObjectContext *reopened = [self newContext];
    NSArray *found = [self fetchPeopleWithPredicate:either
                                    sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]
                                            context:reopened];

    XCTAssertEqual([found count], (NSUInteger)2, @"both disjuncts must count");
}

/* "is it set" is exact for every column type, including the ones whose
   values cannot be compared in SQL at all. */
- (void)testIsNullWorksForEveryType
{
    if (![self databaseAvailable]) return;

    NSManagedObject *full = [self insertPersonNamed:@"Ada" age:36];
    [full setValue:[@"portrait" dataUsingEncoding:NSUTF8StringEncoding] forKey:@"picture"];
    [full setValue:[NSUUID UUID] forKey:@"identifier"];
    [full setValue:@[ @"dark" ] forKey:@"settings"];

    [self insertPersonNamed:@"Grace" age:45];            /* all of them nil */

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];

    for (NSString *key in @[ @"picture", @"identifier", @"settings" ]) {
        NSArray *unset = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"%K == nil", key]
                                        sortDescriptors:nil context:reopened];
        NSArray *set = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"%K != nil", key]
                                      sortDescriptors:nil context:reopened];

        XCTAssertEqual([unset count], (NSUInteger)1, @"%@ == nil", key);
        XCTAssertEqualObjects([[unset firstObject] valueForKey:@"name"], @"Grace", @"%@ == nil", key);
        XCTAssertEqual([set count], (NSUInteger)1, @"%@ != nil", key);
        XCTAssertEqualObjects([[set firstObject] valueForKey:@"name"], @"Ada", @"%@ != nil", key);
    }
}

/* A UUID and a byte string are stored as themselves, so equality is exact
   even though ordering them would mean nothing. */
- (void)testEqualityOnUUIDAndBinaryColumns
{
    if (![self databaseAvailable]) return;

    NSUUID *wanted = [NSUUID UUID];
    NSData *picture = [@"portrait" dataUsingEncoding:NSUTF8StringEncoding];

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    [ada setValue:wanted forKey:@"identifier"];
    [ada setValue:picture forKey:@"picture"];

    NSManagedObject *grace = [self insertPersonNamed:@"Grace" age:45];
    [grace setValue:[NSUUID UUID] forKey:@"identifier"];
    [grace setValue:[@"other" dataUsingEncoding:NSUTF8StringEncoding] forKey:@"picture"];

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];

    NSArray *byUUID = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"identifier == %@", wanted]
                                     sortDescriptors:nil context:reopened];

    XCTAssertEqual([byUUID count], (NSUInteger)1);
    XCTAssertEqualObjects([[byUUID firstObject] valueForKey:@"name"], @"Ada");

    NSArray *byBytes = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"picture == %@", picture]
                                      sortDescriptors:nil context:reopened];

    XCTAssertEqual([byBytes count], (NSUInteger)1);
    XCTAssertEqualObjects([[byBytes firstObject] valueForKey:@"name"], @"Ada");

    NSArray *inList = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"identifier IN %@", @[ wanted ]]
                                     sortDescriptors:nil context:reopened];

    XCTAssertEqual([inList count], (NSUInteger)1);
}

/* Counting asks the database for a count; the answer must not change. */
- (void)testCountMatchesTheFetchItCounts
{
    if (![self databaseAvailable]) return;

    for (int i = 0; i < 10; i++)
        [self insertPersonNamed:[NSString stringWithFormat:@"Person %d", i] age:i];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];

    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"age >= %d", 4]];

    NSError *error = nil;
    NSUInteger counted = [reopened countForFetchRequest:fetch error:&error];
    NSUInteger fetched = [[reopened executeFetchRequest:fetch error:&error] count];

    XCTAssertEqual(counted, (NSUInteger)6, @"count failed: %@", error);
    XCTAssertEqual(counted, fetched);

    /* A count whose predicate does not translate must still be right. */
    [fetch setPredicate:[self namedPredicate:@"Person 3"]];
    XCTAssertEqual([reopened countForFetchRequest:fetch error:&error], (NSUInteger)1);

    /* And a count with a limit keeps Apple's meaning. */
    [fetch setPredicate:nil];
    [fetch setFetchLimit:3];
    XCTAssertEqual([reopened countForFetchRequest:fetch error:&error], (NSUInteger)3);
}


/* Counting related rows is a question SQL answers directly. */
- (void)testCountOfARelationshipInAPredicate
{
    if (![self databaseAvailable]) return;

    NSManagedObject *big = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                        inManagedObjectContext:self.context];
    [big setValue:@"Bletchley" forKey:@"name"];

    NSManagedObject *small = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                          inManagedObjectContext:self.context];
    [small setValue:@"Hut8" forKey:@"name"];

    NSManagedObject *empty = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                          inManagedObjectContext:self.context];
    [empty setValue:@"Empty" forKey:@"name"];

    [[self insertPersonNamed:@"Ada" age:36] setValue:big forKey:@"employer"];
    [[self insertPersonNamed:@"alan" age:41] setValue:big forKey:@"employer"];
    [[self insertPersonNamed:@"Joan" age:44] setValue:big forKey:@"employer"];
    [[self insertPersonNamed:@"Grace" age:45] setValue:small forKey:@"employer"];

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Company"]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]];

    NSError *error = nil;

    [fetch setPredicate:[NSPredicate predicateWithFormat:@"employees.@count > %d", 2]];
    NSArray *crowded = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([crowded count], (NSUInteger)1, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[crowded firstObject] valueForKey:@"name"], @"Bletchley");

    /* Zero has to work too, which is the case a join would get wrong. */
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"employees.@count == %d", 0]];
    NSArray *deserted = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([deserted count], (NSUInteger)1);
    XCTAssertEqualObjects([[deserted firstObject] valueForKey:@"name"], @"Empty");

    /* And counting across a join table. */
    NSManagedObject *ada = [self personNamed:@"Ada" inContext:self.context];
    [ada setValue:[NSSet setWithObject:[self personNamed:@"Grace" inContext:self.context]] forKey:@"friends"];
    if (![self save]) return;

    NSManagedObjectContext *third = [self newContext];
    NSArray *sociable = [self fetchPeopleWithPredicate:[NSPredicate predicateWithFormat:@"friends.@count > %d", 0]
                                       sortDescriptors:nil context:third];

    XCTAssertEqual([sociable count], (NSUInteger)1);
    XCTAssertEqualObjects([[sociable firstObject] valueForKey:@"name"], @"Ada");
}

/* A relationship that is its own inverse is symmetric, and both sides of
   its join table are that one relationship - so a store naming those
   columns after the relationship names them both the same thing, which
   no SQL dialect allows. */
- (void)testReflexiveRelationshipIsSymmetricAcrossReopen
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    NSManagedObject *grace = [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"alan" age:41];

    /* set from one side only */
    [ada setValue:[NSSet setWithObject:grace] forKey:@"peers"];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];

    XCTAssertEqualObjects([[[self personNamed:@"Ada" inContext:reopened]
        valueForKey:@"peers"] valueForKey:@"name"],
        [NSSet setWithObject:@"Grace"]);
    XCTAssertEqualObjects([[[self personNamed:@"Grace" inContext:reopened]
        valueForKey:@"peers"] valueForKey:@"name"],
        [NSSet setWithObject:@"Ada"],
        @"the store answers a reflexive relationship from both sides");
    XCTAssertEqual([[[self personNamed:@"alan" inContext:reopened]
        valueForKey:@"peers"] count], (NSUInteger)0);

    /* And it is a join the SQL can walk. */
    NSArray *peersOfAda = [self fetchPeopleWithPredicate:
        [NSPredicate predicateWithFormat:@"ANY peers.name == %@", @"Ada"]
                                        sortDescriptors:nil
                                                context:reopened];

    XCTAssertEqual([peersOfAda count], (NSUInteger)1);
    XCTAssertEqualObjects([[peersOfAda firstObject] valueForKey:@"name"], @"Grace");

    /* Dropping it from one side drops it from both. */
    [[self personNamed:@"Grace" inContext:reopened] setValue:[NSSet set] forKey:@"peers"];

    NSError *error = nil;
    XCTAssertTrue([reopened save:&error], @"save failed: %@", error);

    NSManagedObjectContext *third = [self newContext];

    XCTAssertEqual([[[self personNamed:@"Ada" inContext:third]
        valueForKey:@"peers"] count], (NSUInteger)0);
    XCTAssertEqual([[[self personNamed:@"Grace" inContext:third]
        valueForKey:@"peers"] count], (NSUInteger)0);
}

/* SUBQUERY narrows the rows before counting them.  A Foundation that
   cannot parse SUBQUERY cannot ask the question at all - gnustep-base
   could not until the patch in the shared gnustep-patches repository - so
   this
   checks the translation where the framework can express it, and skips
   where it cannot. */
- (void)testFilteredCountOfARelationship
{
    if (![self databaseAvailable]) return;

    NSPredicate *predicate = nil;

    @try {
        predicate = [NSPredicate predicateWithFormat:@"SUBQUERY(employees, $e, $e.age > %d).@count > %d", 40, 1];
    } @catch (NSException *exception) {
        return;   /* this Foundation does not do SUBQUERY */
    }

    NSManagedObject *seniors = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                            inManagedObjectContext:self.context];
    [seniors setValue:@"Seniors" forKey:@"name"];

    NSManagedObject *mixed = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                          inManagedObjectContext:self.context];
    [mixed setValue:@"Mixed" forKey:@"name"];

    [[self insertPersonNamed:@"Grace" age:45] setValue:seniors forKey:@"employer"];
    [[self insertPersonNamed:@"alan" age:41] setValue:seniors forKey:@"employer"];
    [[self insertPersonNamed:@"Ada" age:36] setValue:mixed forKey:@"employer"];
    [[self insertPersonNamed:@"Joan" age:44] setValue:mixed forKey:@"employer"];

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Company"]];
    [fetch setPredicate:predicate];

    NSError *error = nil;
    NSArray *found = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([found count], (NSUInteger)1, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[found firstObject] valueForKey:@"name"], @"Seniors");

    /* A filter that no row satisfies counts to zero everywhere. */
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"SUBQUERY(employees, $e, $e.age > %d).@count > %d", 100, 0]];
    XCTAssertEqual([[reopened executeFetchRequest:fetch error:&error] count], (NSUInteger)0);
}


static NSArray *CDSQLNamesOf(NSArray *objects)
{
    return [[objects valueForKey:@"name"] sortedArrayUsingSelector:@selector(compare:)];
}

/* count:(employees) and count:(SUBQUERY(employees, $e, ...)), compared
   with a number: the function over the collection, which is how ODataKit
   writes an OData any(), all() or $count, rather than the key path's
   @count. */
static NSPredicate *CDSQLCountFunction(NSString *collection, NSString *format, NSPredicateOperatorType operator, NSNumber *number)
{
    NSExpression *counted = [NSExpression expressionForKeyPath:collection];

    if (format != nil)
        counted = [NSExpression expressionForSubquery:counted usingIteratorVariable:@"e"
                                            predicate:[NSPredicate predicateWithFormat:format]];

    return [NSComparisonPredicate predicateWithLeftExpression:[NSExpression expressionForFunction:@"count:" arguments:@[ counted ]]
                                              rightExpression:[NSExpression expressionForConstantValue:number]
                                                     modifier:NSDirectPredicateModifier
                                                         type:operator
                                                      options:0];
}

- (void)assertEntity:(NSString *)name predicate:(NSPredicate *)predicate answers:(NSArray *)expected
          translated:(BOOL)translated inContext:(NSManagedObjectContext *)context
{
    NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:name];
    [fetch setPredicate:predicate];

    id store = [[[context persistentStoreCoordinator] persistentStores] firstObject];
    XCTAssertEqual([store _answersFetchRequestInDatabase:fetch], translated, @"%@", predicate);
    if (expected == nil) return;

    NSError *error = nil;
    NSArray *found = [context executeFetchRequest:fetch error:&error];
    XCTAssertNotNil(found, @"%@: %@", predicate, error);
    XCTAssertEqualObjects(CDSQLNamesOf(found), expected, @"%@", predicate);
}

/* Both spellings of a count are the database's to answer, and give what
   the predicate does in memory. */
- (void)testCountFunctionsOfARelationship
{
    if (![self databaseAvailable]) return;

    for (NSString *name in @[ @"Empty", @"Mixed", @"Seniors" ]) {
        NSManagedObject *company = [NSEntityDescription insertNewObjectForEntityForName:@"Company" inManagedObjectContext:self.context];
        [company setValue:name forKey:@"name"];
        if ([name isEqualToString:@"Mixed"]) {
            [[self insertPersonNamed:@"Ada" age:36] setValue:company forKey:@"employer"];
            [[self insertPersonNamed:@"Joan" age:44] setValue:company forKey:@"employer"];
        }
        if ([name isEqualToString:@"Seniors"]) {
            [[self insertPersonNamed:@"Grace" age:45] setValue:company forKey:@"employer"];
            [[self insertPersonNamed:@"alan" age:41] setValue:company forKey:@"employer"];
        }
    }
    NSManagedObject *idle = [self insertPersonNamed:@"Idle" age:30];
    NSManagedObject *loner = [self insertPersonNamed:@"Loner" age:50];
    [idle setValue:[NSSet setWithObject:loner] forKey:@"friends"];
    if (![self save]) return;

    NSManagedObjectContext *context = [self newContext];
    NSArray *companies = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Company"] error:NULL];
    NSArray *formats = @[ [NSNull null], @"$e.age > 40", @"$e.age != nil AND $e.age > 40", @"NOT ($e.age != nil AND $e.age > 40)",
                          @"$e.name == 'Ada' OR $e.name BEGINSWITH 'G'", @"$e.name IN {'alan', 'Joan'}", @"$e.age > 100" ];
    NSPredicateOperatorType operators[] = { NSEqualToPredicateOperatorType, NSNotEqualToPredicateOperatorType, NSLessThanPredicateOperatorType,
                                            NSLessThanOrEqualToPredicateOperatorType, NSGreaterThanPredicateOperatorType,
                                            NSGreaterThanOrEqualToPredicateOperatorType };

    for (id each in formats)
        for (NSUInteger i = 0; i < sizeof(operators) / sizeof(operators[0]); i++)
            for (NSNumber *number in @[ @0, @1, @2 ]) {
                NSPredicate *predicate = CDSQLCountFunction(@"employees", each == [NSNull null] ? nil : each, operators[i], number);

                [self assertEntity:@"Company" predicate:predicate answers:CDSQLNamesOf([companies filteredArrayUsingPredicate:predicate])
                        translated:YES inContext:context];
            }

    /* Through a join table, and to the same entity. */
    [self assertEntity:@"Person" predicate:CDSQLCountFunction(@"friends", @"$e.age > 40", NSGreaterThanPredicateOperatorType, @0)
               answers:@[ @"Idle" ] translated:YES inContext:context];
    [self assertEntity:@"Person" predicate:CDSQLCountFunction(@"friendOf", nil, NSGreaterThanPredicateOperatorType, @0)
               answers:@[ @"Loner" ] translated:YES inContext:context];

    /* The number on the left. */
    NSComparisonPredicate *counted = (NSComparisonPredicate *)CDSQLCountFunction(@"employees", @"$e.age > 40", NSGreaterThanPredicateOperatorType, @1);
    [self assertEntity:@"Company"
             predicate:[NSComparisonPredicate predicateWithLeftExpression:[counted rightExpression] rightExpression:[counted leftExpression]
                                                                 modifier:NSDirectPredicateModifier type:NSLessThanPredicateOperatorType options:0]
               answers:@[ @"Seniors" ] translated:YES inContext:context];
}

/* What a count is compared with, and what it is reached through, are taken
   as they are in memory: a number that is not whole is not cut short, and
   the count through a to-one that is not set is nil, which no number but
   != holds for. */
- (void)testCountsAreComparedAsInMemory
{
    if (![self databaseAvailable]) return;

    NSManagedObject *acme = [NSEntityDescription insertNewObjectForEntityForName:@"Company" inManagedObjectContext:self.context];
    [acme setValue:@"Acme" forKey:@"name"];
    NSManagedObject *alone = [NSEntityDescription insertNewObjectForEntityForName:@"Company" inManagedObjectContext:self.context];
    [alone setValue:@"Alone" forKey:@"name"];
    [[self insertPersonNamed:@"Ada" age:36] setValue:acme forKey:@"employer"];
    [[self insertPersonNamed:@"Grace" age:45] setValue:acme forKey:@"employer"];
    [[self insertPersonNamed:@"Joan" age:44] setValue:alone forKey:@"employer"];
    [self insertPersonNamed:@"Idle" age:30];
    if (![self save]) return;

    NSManagedObjectContext *context = [self newContext];
    NSPredicate *(^format)(NSString *) = ^(NSString *text) { return [NSPredicate predicateWithFormat:text]; };

    [self assertEntity:@"Company" predicate:format(@"employees.@count < 1.5") answers:@[ @"Alone" ] translated:YES inContext:context];
    [self assertEntity:@"Company" predicate:format(@"employees.@count == 1.5") answers:@[] translated:YES inContext:context];
    [self assertEntity:@"Company" predicate:format(@"employees.@count == 1.0") answers:@[ @"Alone" ] translated:YES inContext:context];

    [self assertEntity:@"Person" predicate:format(@"employer.employees.@count == 2") answers:@[ @"Ada", @"Grace" ] translated:YES inContext:context];
    [self assertEntity:@"Person" predicate:format(@"employer.employees.@count < 2") answers:@[ @"Joan" ] translated:YES inContext:context];
    [self assertEntity:@"Person" predicate:format(@"employer.employees.@count == 0") answers:@[] translated:YES inContext:context];
    [self assertEntity:@"Person" predicate:format(@"employer.employees.@count != 2") answers:@[ @"Idle", @"Joan" ] translated:YES inContext:context];
    [self assertEntity:@"Person" predicate:format(@"SUBQUERY(employer.employees, $e, $e.age > 40).@count == 0") answers:@[] translated:YES inContext:context];

    /* As ODataKit asks it: of those there are. */
    NSPredicate *none = CDSQLCountFunction(@"employer.employees", @"$e.age > 44", NSEqualToPredicateOperatorType, @0);
    [self assertEntity:@"Person" predicate:[NSCompoundPredicate andPredicateWithSubpredicates:@[ format(@"employer != nil"), none ]]
               answers:@[ @"Joan" ] translated:YES inContext:context];

    /* Across another to-many, the function counts the collections. */
    [self assertEntity:@"Company" predicate:CDSQLCountFunction(@"employees.friends", nil, NSGreaterThanPredicateOperatorType, @0)
               answers:nil translated:NO inContext:context];
}


/* Sorting on a value that lives in another table: the store joins it in
   rather than sorting in memory, and a row with nothing related still
   sorts - which is why the join is a LEFT one. */
- (void)testSortingAcrossAToOneRelationship
{
    if (![self databaseAvailable]) return;

    NSManagedObject *acme = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                         inManagedObjectContext:self.context];
    [acme setValue:@"Acme" forKey:@"name"];

    NSManagedObject *zenith = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                           inManagedObjectContext:self.context];
    [zenith setValue:@"Zenith" forKey:@"name"];

    [[self insertPersonNamed:@"Worker at Zenith" age:30] setValue:zenith forKey:@"employer"];
    [[self insertPersonNamed:@"Worker at Acme" age:31] setValue:acme forKey:@"employer"];
    [self insertPersonNamed:@"Unemployed" age:32];      /* no employer at all */

    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSArray *byEmployer = [self fetchPeopleWithPredicate:nil
                                         sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"employer.name" ascending:YES],
                                                            [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]
                                                 context:reopened];

    XCTAssertEqual([byEmployer count], (NSUInteger)3, @"the employer-less row must not be dropped");

    NSMutableArray *names = [NSMutableArray array];

    for (NSManagedObject *person in byEmployer)
        [names addObject:[person valueForKey:@"name"]];

    /* A missing value sorts as Core Data's SQLite store sorts it: less
       than any value, so first ascending - whatever the server's own
       order (PostgreSQL's is the other way). */
    XCTAssertEqualObjects(names, (@[ @"Unemployed", @"Worker at Acme", @"Worker at Zenith" ]));

    /* And last descending. */
    NSArray *descending = [self fetchPeopleWithPredicate:nil
                                         sortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"employer.name" ascending:NO] ]
                                                 context:reopened];
    XCTAssertEqualObjects([[descending lastObject] valueForKey:@"name"], @"Unemployed");

    /* Descending, and combined with a predicate and a limit - which are
       only pushed into SQL when the sort is. */
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"employer != nil"]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"employer.name" ascending:NO] ]];
    [fetch setFetchLimit:1];

    NSError *error = nil;
    NSArray *top = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([top count], (NSUInteger)1, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[top firstObject] valueForKey:@"name"], @"Worker at Zenith");
}

/* Sorting on a to-many has no single value to sort by, so it stays in
   memory - and must still answer correctly. */
- (void)testSortingAcrossAToManyStillAnswers
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    [self insertPersonNamed:@"Grace" age:45];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Company"]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"employees.name" ascending:YES] ]];

    NSError *error = nil;
    NSArray *found = nil;

    @try {
        found = [reopened executeFetchRequest:fetch error:&error];
    } @catch (NSException *exception) {
        return;   /* the framework may refuse the descriptor outright */
    }

    XCTAssertNotNil(found, @"fetch failed: %@", error);
}


/* A dictionary result asks for values, so the store reads columns instead
   of building objects - and lets the database do DISTINCT, GROUP BY and the
   aggregate. */
- (void)testDictionaryResultsAreReadAsColumns
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"alan" age:41];
    [self insertPersonNamed:@"Joan" age:41];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];

    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setResultType:NSDictionaryResultType];
    [fetch setPropertiesToFetch:@[ @"name", @"age" ]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"age" ascending:YES] ]];

    NSError *error = nil;
    NSArray *rows = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([rows count], (NSUInteger)4, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[rows firstObject] objectForKey:@"name"], @"Ada");
    XCTAssertEqualObjects([[rows firstObject] objectForKey:@"age"], @36);
    XCTAssertNil([[rows firstObject] objectForKey:@"score"], @"only what was asked for");

    /* DISTINCT over one column. */
    [fetch setPropertiesToFetch:@[ @"age" ]];
    [fetch setReturnsDistinctResults:YES];

    NSArray *ages = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([ages count], (NSUInteger)3, @"41 appears twice but distinctly once");
}

- (void)testAggregateInADictionaryResult
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:36];
    [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"alan" age:41];
    if (![self save]) return;

    NSExpressionDescription *oldest = [[NSExpressionDescription alloc] init];
    [oldest setName:@"oldest"];
    [oldest setExpression:[NSExpression expressionForFunction:@"max:"
                                                    arguments:@[ [NSExpression expressionForKeyPath:@"age"] ]]];
    [oldest setExpressionResultType:NSInteger64AttributeType];

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];

    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setResultType:NSDictionaryResultType];
    [fetch setPropertiesToFetch:@[ oldest ]];

    NSError *error = nil;
    NSArray *rows = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([rows count], (NSUInteger)1, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[rows firstObject] objectForKey:@"oldest"], @45);
}


/* Grouped reports: the database groups, counts and filters the groups. */
- (void)testGroupByWithAnAggregate
{
    if (![self databaseAvailable]) return;

    /* Three at Bletchley, one at Hut8, told apart by the employer's name
       through a plain attribute so the grouping stays on one table. */
    [self insertPersonNamed:@"Ada" age:41];
    [self insertPersonNamed:@"alan" age:41];
    [self insertPersonNamed:@"Joan" age:41];
    [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"Mary" age:36];
    if (![self save]) return;

    NSExpressionDescription *headcount = [[NSExpressionDescription alloc] init];
    [headcount setName:@"headcount"];
    [headcount setExpression:[NSExpression expressionForFunction:@"count:"
                                                       arguments:@[ [NSExpression expressionForKeyPath:@"name"] ]]];
    [headcount setExpressionResultType:NSInteger64AttributeType];

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];

    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setResultType:NSDictionaryResultType];
    [fetch setPropertiesToFetch:@[ @"age", headcount ]];
    [fetch setPropertiesToGroupBy:@[ @"age" ]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"age" ascending:YES] ]];

    NSError *error = nil;
    NSArray *rows = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([rows count], (NSUInteger)3, @"one row per age: %@", error);
    XCTAssertEqualObjects([[rows firstObject] objectForKey:@"age"], @36);
    XCTAssertEqualObjects([[rows firstObject] objectForKey:@"headcount"], @1);
    XCTAssertEqualObjects([[rows objectAtIndex:1] objectForKey:@"age"], @41);
    XCTAssertEqualObjects([[rows objectAtIndex:1] objectForKey:@"headcount"], @3);
}

/* HAVING names what the query selects, and keeps only the groups that
   pass. */
- (void)testGroupByWithHaving
{
    if (![self databaseAvailable]) return;

    [self insertPersonNamed:@"Ada" age:41];
    [self insertPersonNamed:@"alan" age:41];
    [self insertPersonNamed:@"Joan" age:41];
    [self insertPersonNamed:@"Grace" age:45];
    [self insertPersonNamed:@"Mary" age:36];
    if (![self save]) return;

    NSExpressionDescription *headcount = [[NSExpressionDescription alloc] init];
    [headcount setName:@"headcount"];
    [headcount setExpression:[NSExpression expressionForFunction:@"count:"
                                                       arguments:@[ [NSExpression expressionForKeyPath:@"name"] ]]];
    [headcount setExpressionResultType:NSInteger64AttributeType];

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];

    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setResultType:NSDictionaryResultType];
    [fetch setPropertiesToFetch:@[ @"age", headcount ]];
    [fetch setPropertiesToGroupBy:@[ @"age" ]];
    /* The aggregate written out, which is the form Apple documents and
       the only one this framework's in-memory grouping understands. */
    [fetch setHavingPredicate:[NSPredicate predicateWithFormat:@"count:(name) > %d", 1]];

    NSError *error = nil;
    NSArray *rows = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([rows count], (NSUInteger)1, @"only the group of three: %@", error);
    XCTAssertEqualObjects([[rows firstObject] objectForKey:@"age"], @41);
    XCTAssertEqualObjects([[rows firstObject] objectForKey:@"headcount"], @3);

    /* Sorting by the aggregate itself, which only a grouped query can do:
       the name exists on the row, not on any object, so the order has to
       be taken after the rows are built. */
    [fetch setHavingPredicate:nil];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"headcount" ascending:NO] ]];

    rows = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([rows count], (NSUInteger)3, @"fetch failed: %@", error);
    XCTAssertEqualObjects([[rows firstObject] objectForKey:@"headcount"], @3);

    /* A predicate narrows the rows before they are grouped. */
    [fetch setSortDescriptors:nil];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"age > %d", 40]];

    rows = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([rows count], (NSUInteger)2, @"36 is filtered out before grouping: %@", error);
}

/* An aggregate over a related entity reads a column of another table, so
   the table has to be joined in.  The join is a LEFT JOIN, which is what
   makes a company with no employees a row with a count of nought rather
   than no row at all. */
- (void)testAggregatesAcrossARelationship
{
    if (![self databaseAvailable]) return;

    NSManagedObject *acme = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                         inManagedObjectContext:self.context];
    NSManagedObject *globex = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                           inManagedObjectContext:self.context];
    NSManagedObject *initech = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                            inManagedObjectContext:self.context];

    [acme setValue:@"Acme" forKey:@"name"];
    [globex setValue:@"Globex" forKey:@"name"];
    [initech setValue:@"Initech" forKey:@"name"];

    [[self insertPersonNamed:@"Ada" age:41] setValue:acme forKey:@"employer"];
    [[self insertPersonNamed:@"Alan" age:41] setValue:acme forKey:@"employer"];
    [[self insertPersonNamed:@"Grace" age:45] setValue:globex forKey:@"employer"];

    if (![self save]) return;

    NSExpressionDescription *headcount = [[NSExpressionDescription alloc] init];
    [headcount setName:@"headcount"];
    [headcount setExpression:[NSExpression expressionForFunction:@"count:"
                                                       arguments:@[ [NSExpression expressionForKeyPath:@"employees"] ]]];
    [headcount setExpressionResultType:NSInteger64AttributeType];

    NSExpressionDescription *totalAge = [[NSExpressionDescription alloc] init];
    [totalAge setName:@"totalAge"];
    [totalAge setExpression:[NSExpression expressionForFunction:@"sum:"
                                                      arguments:@[ [NSExpression expressionForKeyPath:@"employees.age"] ]]];
    [totalAge setExpressionResultType:NSInteger64AttributeType];

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];

    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Company"]];
    [fetch setResultType:NSDictionaryResultType];
    [fetch setPropertiesToFetch:@[ @"name", headcount, totalAge ]];
    [fetch setPropertiesToGroupBy:@[ @"name" ]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]];

    NSError *error = nil;
    NSArray *rows = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([rows count], (NSUInteger)3, @"fetch failed: %@", error);

    XCTAssertEqualObjects([rows[0] objectForKey:@"name"], @"Acme");
    XCTAssertEqualObjects([rows[0] objectForKey:@"headcount"], @2);
    XCTAssertEqualObjects([rows[0] objectForKey:@"totalAge"], @82);

    XCTAssertEqualObjects([rows[1] objectForKey:@"name"], @"Globex");
    XCTAssertEqualObjects([rows[1] objectForKey:@"headcount"], @1);
    XCTAssertEqualObjects([rows[1] objectForKey:@"totalAge"], @45);

    /* Nobody works there: counted as none, and summing nothing is not a
       number at all, so the row carries no key for it. */
    XCTAssertEqualObjects([rows[2] objectForKey:@"name"], @"Initech");
    XCTAssertEqualObjects([rows[2] objectForKey:@"headcount"], @0);
    XCTAssertNil([rows[2] objectForKey:@"totalAge"]);
}

/* The same aggregate with nothing to group by: one row for the lot. */
- (void)testAggregateAcrossARelationshipWithoutGrouping
{
    if (![self databaseAvailable]) return;

    NSManagedObject *acme = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                         inManagedObjectContext:self.context];
    [acme setValue:@"Acme" forKey:@"name"];

    [[self insertPersonNamed:@"Ada" age:41] setValue:acme forKey:@"employer"];
    [[self insertPersonNamed:@"Grace" age:45] setValue:acme forKey:@"employer"];
    [self insertPersonNamed:@"unemployed" age:99];

    if (![self save]) return;

    NSExpressionDescription *totalAge = [[NSExpressionDescription alloc] init];
    [totalAge setName:@"totalAge"];
    [totalAge setExpression:[NSExpression expressionForFunction:@"sum:"
                                                      arguments:@[ [NSExpression expressionForKeyPath:@"employees.age"] ]]];
    [totalAge setExpressionResultType:NSInteger64AttributeType];

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];

    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Company"]];
    [fetch setResultType:NSDictionaryResultType];
    [fetch setPropertiesToFetch:@[ totalAge ]];

    NSError *error = nil;
    NSArray *rows = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([rows count], (NSUInteger)1, @"fetch failed: %@", error);
    /* The unemployed person works for no company, so no company counts her. */
    XCTAssertEqualObjects([[rows firstObject] objectForKey:@"totalAge"], @86);
}

/* Across a to-one there is no fan-out - a row joins to at most one - so an
   aggregate over the fetched rows themselves can be asked for alongside
   one that reaches across. */
- (void)testAggregateAcrossAToOneRelationship
{
    if (![self databaseAvailable]) return;

    NSManagedObject *acme = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                         inManagedObjectContext:self.context];
    NSManagedObject *globex = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                           inManagedObjectContext:self.context];

    [acme setValue:@"Acme" forKey:@"name"];
    [globex setValue:@"Globex" forKey:@"name"];

    [[self insertPersonNamed:@"Ada" age:41] setValue:acme forKey:@"employer"];
    [[self insertPersonNamed:@"Alan" age:41] setValue:globex forKey:@"employer"];
    [[self insertPersonNamed:@"Grace" age:45] setValue:acme forKey:@"employer"];

    if (![self save]) return;

    NSExpressionDescription *headcount = [[NSExpressionDescription alloc] init];
    [headcount setName:@"headcount"];
    [headcount setExpression:[NSExpression expressionForFunction:@"count:"
                                                       arguments:@[ [NSExpression expressionForKeyPath:@"name"] ]]];
    [headcount setExpressionResultType:NSInteger64AttributeType];

    NSExpressionDescription *lastEmployer = [[NSExpressionDescription alloc] init];
    [lastEmployer setName:@"lastEmployer"];
    [lastEmployer setExpression:[NSExpression expressionForFunction:@"max:"
                                                          arguments:@[ [NSExpression expressionForKeyPath:@"employer.name"] ]]];
    [lastEmployer setExpressionResultType:NSStringAttributeType];

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];

    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setResultType:NSDictionaryResultType];
    [fetch setPropertiesToFetch:@[ @"age", headcount, lastEmployer ]];
    [fetch setPropertiesToGroupBy:@[ @"age" ]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"age" ascending:YES] ]];

    NSError *error = nil;
    NSArray *rows = [reopened executeFetchRequest:fetch error:&error];

    XCTAssertEqual([rows count], (NSUInteger)2, @"fetch failed: %@", error);

    XCTAssertEqualObjects([rows[0] objectForKey:@"age"], @41);
    XCTAssertEqualObjects([rows[0] objectForKey:@"headcount"], @2);
    XCTAssertEqualObjects([rows[0] objectForKey:@"lastEmployer"], @"Globex");

    XCTAssertEqualObjects([rows[1] objectForKey:@"age"], @45);
    XCTAssertEqualObjects([rows[1] objectForKey:@"headcount"], @1);
    XCTAssertEqualObjects([rows[1] objectForKey:@"lastEmployer"], @"Acme");
}

/* Two independent to-many joins multiply each other's rows, so the store
   declines the request rather than answering with the product.  What
   happens then is the framework's business - it may shape the rows itself,
   or refuse - so this asserts only that nothing comes back wrong. */
- (void)testAggregatesOverTwoRelationshipsAreNeverMultiplied
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:41];
    NSManagedObject *alan = [self insertPersonNamed:@"Alan" age:41];
    NSManagedObject *grace = [self insertPersonNamed:@"Grace" age:45];

    [ada setValue:[NSSet setWithObjects:alan, grace, nil] forKey:@"friends"];
    [alan setValue:[NSSet setWithObject:grace] forKey:@"friends"];

    if (![self save]) return;

    NSExpressionDescription *friendCount = [[NSExpressionDescription alloc] init];
    [friendCount setName:@"friendCount"];
    [friendCount setExpression:[NSExpression expressionForFunction:@"count:"
                                                         arguments:@[ [NSExpression expressionForKeyPath:@"friends"] ]]];
    [friendCount setExpressionResultType:NSInteger64AttributeType];

    NSExpressionDescription *friendOfCount = [[NSExpressionDescription alloc] init];
    [friendOfCount setName:@"friendOfCount"];
    [friendOfCount setExpression:[NSExpression expressionForFunction:@"count:"
                                                           arguments:@[ [NSExpression expressionForKeyPath:@"friendOf"] ]]];
    [friendOfCount setExpressionResultType:NSInteger64AttributeType];

    NSManagedObjectContext *reopened = [self newContext];
    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];

    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];
    [fetch setResultType:NSDictionaryResultType];
    [fetch setPropertiesToFetch:@[ @"name", friendCount, friendOfCount ]];
    [fetch setPropertiesToGroupBy:@[ @"name" ]];

    NSError *error = nil;
    NSArray *rows = nil;

    @try {
        rows = [reopened executeFetchRequest:fetch error:&error];
    } @catch (NSException *exception) {
        rows = nil;
    }

    if (rows == nil)
        return;   /* declined all the way up, which is a fine answer */

    for (NSDictionary *row in rows) {
        NSNumber *friends = [row objectForKey:@"friendCount"];
        NSNumber *friendOf = [row objectForKey:@"friendOfCount"];

        if ([[row objectForKey:@"name"] isEqual:@"Ada"]) {
            XCTAssertEqualObjects(friends, @2);
            XCTAssertTrue(friendOf == nil || [friendOf isEqual:@0]);
        }
        if ([[row objectForKey:@"name"] isEqual:@"Grace"]) {
            XCTAssertTrue(friends == nil || [friends isEqual:@0]);
            XCTAssertEqualObjects(friendOf, @2);
        }
    }
}

/* A predicate names a row with a managed object or its object ID:
   SELF == object, SELF IN objects, employer == objectID.  The store
   translates each of those to a primary key, so they work whichever of the
   two the caller had to hand.

   The exception is a predicate the store cannot translate at all, which it
   evaluates over the objects it fetched: there an object ID equals nothing,
   so the row is not matched.  Apple's CoreData does the same for a store
   like this one (checked 2026-09-26) - its own SQLite store normalises such
   a predicate first, but that happens inside the store, and a store outside
   the framework does not get it.  The last case below is that behaviour,
   asserted so it is a decision rather than a surprise. */
- (void)testObjectsAndObjectIDsInPredicates
{
    if (![self databaseAvailable]) return;

    NSManagedObject *acme = [NSEntityDescription insertNewObjectForEntityForName:@"Company"
                                                         inManagedObjectContext:self.context];
    [acme setValue:@"Acme" forKey:@"name"];
    [[self insertPersonNamed:@"Ada" age:41] setValue:acme forKey:@"employer"];
    [[self insertPersonNamed:@"Grace" age:45] setValue:acme forKey:@"employer"];
    [self insertPersonNamed:@"Edsger" age:50];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *ada = [self personNamed:@"Ada" inContext:reopened];
    NSManagedObjectID *adaID = [ada objectID];
    NSManagedObjectID *companyID = [[ada valueForKey:@"employer"] objectID];

    NSFetchRequest *fetch = [[NSFetchRequest alloc] init];
    [fetch setEntity:[[self.model entitiesByName] objectForKey:@"Person"]];

    NSError *error = nil;

    [fetch setPredicate:[NSPredicate predicateWithFormat:@"SELF == %@", adaID]];
    XCTAssertEqual([[reopened executeFetchRequest:fetch error:&error] count], (NSUInteger)1,
        @"SELF == an object ID names that row: %@", error);
    XCTAssertEqual([reopened countForFetchRequest:fetch error:&error], (NSUInteger)1,
        @"and counts it: %@", error);

    [fetch setPredicate:[NSPredicate predicateWithFormat:@"SELF == %@", ada]];
    XCTAssertEqual([[reopened executeFetchRequest:fetch error:&error] count], (NSUInteger)1,
        @"SELF == a managed object names that row: %@", error);

    [fetch setPredicate:[NSPredicate predicateWithFormat:@"SELF IN %@", @[ adaID ]]];
    XCTAssertEqual([[reopened executeFetchRequest:fetch error:&error] count], (NSUInteger)1,
        @"SELF IN a list of object IDs names those rows: %@", error);

    [fetch setPredicate:[NSPredicate predicateWithFormat:@"employer == %@", companyID]];
    XCTAssertEqual([[reopened executeFetchRequest:fetch error:&error] count], (NSUInteger)2,
        @"a relationship compared with an object ID: %@", error);

    [fetch setPredicate:[NSPredicate predicateWithFormat:@"employer == %@", [ada valueForKey:@"employer"]]];
    XCTAssertEqual([[reopened executeFetchRequest:fetch error:&error] count], (NSUInteger)2,
        @"a relationship compared with a managed object: %@", error);

    /* Untranslatable, so evaluated over the fetched objects, where an object
       ID equals none of them.  Apple answers the same here. */
    [fetch setPredicate:[NSCompoundPredicate orPredicateWithSubpredicates:@[
        [NSPredicate predicateWithFormat:@"employer == %@", companyID],
        [self namedPredicate:@"nobody"] ]]];
    XCTAssertEqual([[reopened executeFetchRequest:fetch error:&error] count], (NSUInteger)0,
        @"a row named in a predicate the store cannot translate is not matched: %@", error);
}

/* -- regular expressions ----------------------------------------------- */

/* MATCHES runs in the server where the pattern can be said exactly in its
   syntax, and in memory where it cannot; either way it has to select what
   NSPredicate itself selects.  The strings are the awkward ones: line
   terminators at the end and inside, \r\n, accents, a character outside
   the Basic Multilingual Plane, a tab. */
static NSArray *CDRegexSubjects(void)
{
    return @[ @"Chai", @"chai", @"Chang", @"ab", @"ab\n", @"ab\r\n", @"a\nb", @"a\rb", @"ab ",
              @"Côte", @"x.y", @"xzy", @"a b", @"tab\there", @"\U0001D11Eclef", @"", @"aab", @"ba" ];
}

/* Patterns the backends write in their own syntax. */
static NSArray *CDRegexTranslatable(void)
{
    return @[ @"Ch.*", @".*ai", @"a.b", @"(?s)a.b", @"ab\\Z", @"ab\\z", @"\\Aab\\z", @"a\\nb",
              @"[a-c]+", @"[^a]a", @"x\\.y", @"C.te", @"(a|x).*", @"(?:(?!a).){1}b",
              @"a{1,2}b\\n?", @"a+?b", @".{4}", @"(?s).*(?:ai).*", @"a b", @"tab\\there", @".*",
              @".clef", @"(ab|a)(\\r\\n)?", @"[\\n\\r]*ab[\\n\\r]*",
              @".{3}", @"ab.", @"ab.\\n", @"ab\\r.", @"a..", @"a[^x]b", @"ab[^x]\\n" ];
}

/* Patterns outside that part of ICU's syntax: evaluated in memory, where
   the server's syntax might not mean the same.  (^ and $ are multiline in
   Apple's MATCHES and not in gnustep-base's, so only patterns on which the
   two agree are here.) */
static NSArray *CDRegexUntranslatable(void)
{
    return @[ @"\\w+", @"\\d*", @"\\s*ab", @"[[:alpha:]]+", @"(?<=a)b", @"(a)\\1b", @"(?i)chai", @"a++b", @"\\p{L}+", @"ab\\b",
              @"ab$", @"^ab$", @"^a.*" ];
}

- (void)assertMatchesAgreeWithMemoryForPatterns:(NSArray *)patterns caseInsensitive:(BOOL)caseInsensitive
{
    NSArray *subjects = CDRegexSubjects();
    int age = 0;

    for (NSString *subject in subjects)
        [self insertPersonNamed:subject age:age++];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];

    for (NSString *pattern in patterns) {
        NSString *format = caseInsensitive ? @"name MATCHES[c] %@" : @"name MATCHES %@";
        NSPredicate *predicate = [NSPredicate predicateWithFormat:format, pattern];
        NSMutableArray *expected = [NSMutableArray array];

        for (NSString *subject in subjects) {
            if ([predicate evaluateWithObject:@{ @"name" : subject }])
                [expected addObject:subject];
        }

        NSArray *found = [[self fetchPeopleWithPredicate:predicate sortDescriptors:nil context:reopened] valueForKey:@"name"];

        XCTAssertEqualObjects([NSSet setWithArray:found], [NSSet setWithArray:expected],
                              @"%@ %@: found %@, NSPredicate %@", format, pattern, found, expected);
    }
}

- (id)storeForRegularExpressions
{
    return [[[self.context persistentStoreCoordinator] persistentStores] firstObject];
}

- (void)testMatchesAgreesWithMemoryWhereTranslated
{
    if (![self databaseAvailable]) return;

    for (NSString *pattern in CDRegexTranslatable())
        XCTAssertNotNil([[self storeForRegularExpressions] regularExpressionForPattern:pattern caseInsensitive:NO],
                        @"%@ should be matched by the server", pattern);
    [self assertMatchesAgreeWithMemoryForPatterns:CDRegexTranslatable() caseInsensitive:NO];
}

- (void)testMatchesAgreesWithMemoryWhereNotTranslated
{
    if (![self databaseAvailable]) return;

    [self assertMatchesAgreeWithMemoryForPatterns:[CDRegexUntranslatable() arrayByAddingObject:@""] caseInsensitive:NO];
}

- (void)testMatchesCaseInsensitive
{
    if (![self databaseAvailable]) return;

    [self assertMatchesAgreeWithMemoryForPatterns:@[ @"chai", @"CH.*", @"cÔte", @"[A-C]+" ] caseInsensitive:YES];
}

/* A pattern the server cannot say exactly is not passed to it: the parts
   of ICU's syntax whose meaning differs elsewhere. */
- (void)testUntranslatablePatternsStayInMemory
{
    if (![self databaseAvailable]) return;

    id store = [self storeForRegularExpressions];
    BOOL icu = ([store regularExpressionForPattern:@"\\w+" caseInsensitive:NO] != nil);

    /* MySQL 8's are ICU's own, so it takes them all; the others take none
       of these. */
    for (NSString *pattern in CDRegexUntranslatable()) {
        if (icu)
            XCTAssertNotNil([store regularExpressionForPattern:pattern caseInsensitive:NO], @"%@", pattern);
        else
            XCTAssertNil([store regularExpressionForPattern:pattern caseInsensitive:NO], @"%@", pattern);
    }
}

/* -- optimistic locking ------------------------------------------------ */

/* Two clients read the same row; the second one to save is writing over a
   version it never saw, and has to be told so rather than winning silently.
   Each context here has its own coordinator and its own connection, which is
   what two processes look like from the database's side.
 
   Which layer notices is up to the framework: a context that re-reads the
   row at save time catches it before the store is ever asked (both Apple's
   CoreData and FreeCoreData do), and the store's own check is the backstop
   for what a context cannot see.  What matters here is that the save is
   refused either way - the store-level check is exercised directly by
   -testStoreRefusesAStaleUpdate below. */
- (void)testStaleUpdateIsReportedAsAConflict
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    NSManagedObjectContext *first = [self newContext];
    NSManagedObjectContext *second = [self newContext];

    /* Both read the row through their own store, so both expect version 1. */
    NSManagedObject *inFirst = [self personNamed:@"Ada" inContext:first];
    NSManagedObject *inSecond = [self personNamed:@"Ada" inContext:second];

    XCTAssertEqualObjects([inFirst valueForKey:@"age"], @36);
    XCTAssertEqualObjects([inSecond valueForKey:@"age"], @36);

    NSError *error = nil;

    [inFirst setValue:@40 forKey:@"age"];
    XCTAssertTrue([first save:&error], @"the first save should succeed: %@", error);

    [inSecond setValue:@50 forKey:@"age"];

    error = nil;
    XCTAssertFalse([second save:&error], @"the second save should have been refused");
    XCTAssertNotNil(error);

    /* The row keeps what the first client wrote. */
    XCTAssertEqualObjects([[self personNamed:@"Ada" inContext:[self newContext]] valueForKey:@"age"], @40);
    XCTAssertEqualObjects([ada valueForKey:@"name"], @"Ada");
}

/* The store's own check, exercised where the context cannot mask it: the
   save request is handed to the store directly, after another client has
   moved the row on.  This is the path that protects against writers the
   framework knows nothing about. */
- (void)testStoreRefusesAStaleUpdate
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    NSManagedObjectContext *reader = [self newContext];
    NSManagedObject *inReader = [self personNamed:@"Ada" inContext:reader];
    NSManagedObjectID *objectID = [inReader objectID];

    XCTAssertEqualObjects([inReader valueForKey:@"name"], @"Ada");   /* version 1 */

    /* Another client moves the row on. */
    NSManagedObjectContext *writer = [self newContext];
    NSManagedObject *inWriter = [self personNamed:@"Ada" inContext:writer];
    NSError *error = nil;

    [inWriter setValue:@"Ada Lovelace" forKey:@"name"];
    XCTAssertTrue([writer save:&error], @"the first save should succeed: %@", error);

    /* Hand the stale update straight to the store. */
    [inReader setValue:@"Ada L" forKey:@"name"];

    NSIncrementalStore *store = (NSIncrementalStore *)
        [[[reader persistentStoreCoordinator] persistentStores] firstObject];
    NSSaveChangesRequest *request =
        [[NSSaveChangesRequest alloc] initWithInsertedObjects:nil
                                              updatedObjects:[NSSet setWithObject:inReader]
                                              deletedObjects:nil
                                               lockedObjects:nil];

    error = nil;
    id result = [store executeRequest:request withContext:reader error:&error];

    XCTAssertNil(result, @"the store should have refused a stale update");
    XCTAssertEqual([error code], (NSInteger)NSPersistentStoreSaveConflictsError);

    NSArray *conflicts = [[error userInfo] objectForKey:NSPersistentStoreSaveConflictsErrorKey];

    XCTAssertEqual([conflicts count], (NSUInteger)1);

    NSMergeConflict *conflict = [conflicts firstObject];

    XCTAssertEqualObjects([[[conflict sourceObject] objectID] URIRepresentation], [objectID URIRepresentation]);
    XCTAssertEqual([conflict oldVersionNumber], (NSUInteger)1);
    XCTAssertEqual([conflict newVersionNumber], (NSUInteger)2);
    XCTAssertEqualObjects([[conflict persistedSnapshot] objectForKey:@"name"], @"Ada Lovelace",
                          @"the conflict should carry the row as it now stands");

    /* Nothing of the refused save reached the database. */
    XCTAssertEqualObjects([[self personNamed:@"Ada Lovelace" inContext:[self newContext]] valueForKey:@"name"],
                          @"Ada Lovelace");
    XCTAssertEqualObjects([ada valueForKey:@"name"], @"Ada");
}

/* A batch update bumps the rows behind every context's back, which is the
   same situation seen from one process. */
- (void)testUpdateAfterABatchUpdateConflicts
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    NSManagedObjectContext *reader = [self newContext];
    NSManagedObject *inReader = [self personNamed:@"Ada" inContext:reader];

    XCTAssertEqualObjects([inReader valueForKey:@"age"], @36);

    NSBatchUpdateRequest *request = [[NSBatchUpdateRequest alloc] initWithEntityName:@"Person"];
    [request setPropertiesToUpdate:@{ @"age" : @99 }];

    NSError *error = nil;
    XCTAssertNotNil([reader executeRequest:request error:&error], @"batch update failed: %@", error);

    [inReader setValue:@50 forKey:@"age"];

    /* Straight to the store: whether a context refreshes its objects after a
       batch request is the framework's business, and this is about the
       store noticing that the row moved on. */
    NSIncrementalStore *store = (NSIncrementalStore *)
        [[[reader persistentStoreCoordinator] persistentStores] firstObject];
    NSSaveChangesRequest *save =
        [[NSSaveChangesRequest alloc] initWithInsertedObjects:nil
                                              updatedObjects:[NSSet setWithObject:inReader]
                                              deletedObjects:nil
                                               lockedObjects:nil];

    error = nil;
    XCTAssertNil([store executeRequest:save withContext:reader error:&error],
                 @"a save over a batch-updated row should be refused");
    XCTAssertEqual([error code], (NSInteger)NSPersistentStoreSaveConflictsError);
}

/* Two contexts on one coordinator read through one store, so the store
   cannot tell their saves apart: the context's own check does, comparing
   the version each context read with the row's. */
- (void)testContextsSharingACoordinatorConflict
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    NSManagedObjectContext *first = [self newContext];
    NSManagedObjectContext *second = [[NSManagedObjectContext alloc]
        initWithConcurrencyType:NSConfinementConcurrencyType];
    [second setPersistentStoreCoordinator:[first persistentStoreCoordinator]];

    NSManagedObject *inFirst = [self personNamed:@"Ada" inContext:first];
    NSManagedObject *inSecond = [self personNamed:@"Ada" inContext:second];
    XCTAssertEqualObjects([inFirst valueForKey:@"age"], @36);
    XCTAssertEqualObjects([inSecond valueForKey:@"age"], @36);

    NSError *error = nil;
    [inFirst setValue:@40 forKey:@"age"];
    XCTAssertTrue([first save:&error], @"the first save should succeed: %@", error);

    [inSecond setValue:@50 forKey:@"age"];
    error = nil;
    XCTAssertFalse([second save:&error], @"the second save should have been refused");
    XCTAssertEqual([error code], (NSInteger)NSManagedObjectMergeError);

    XCTAssertEqualObjects([[self personNamed:@"Ada" inContext:[self newContext]] valueForKey:@"age"], @40);
    XCTAssertEqualObjects([ada valueForKey:@"name"], @"Ada");
}

/* Private-queue contexts for the locking tests below: on the coordinator
   given, or on a coordinator (and connection) of their own. */
- (NSManagedObjectContext *)lockingContextOn:(NSPersistentStoreCoordinator *)coordinator
{
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc]
        initWithConcurrencyType:NSPrivateQueueConcurrencyType];
    [context setPersistentStoreCoordinator:coordinator ?: [[self newContext] persistentStoreCoordinator]];
    return context;
}

/* Ada as the context reads her, realized, so it holds the row's version. */
- (NSManagedObject *)lockingAdaIn:(NSManagedObjectContext *)context
{
    __block NSManagedObject *ada = nil;
    [context performBlockAndWait:^{
        ada = [self personNamed:@"Ada" inContext:context];
        (void)[ada valueForKey:@"age"];
    }];
    return ada;
}

- (BOOL)lockingSetAge:(int)age of:(NSManagedObject *)person error:(NSError **)error
{
    __block BOOL saved = NO;
    __block NSError *saveError = nil;
    NSManagedObjectContext *context = [person managedObjectContext];
    [context performBlockAndWait:^{
        [person setValue:@(age) forKey:@"age"];
        NSError *localError = nil;
        saved = [context save:&localError];
        saveError = localError;
    }];
    if (error != NULL)
        *error = saveError;
    return saved;
}

- (int)lockingStoredAge
{
    NSManagedObjectContext *fresh = [self lockingContextOn:nil];
    NSManagedObject *ada = [self lockingAdaIn:fresh];
    __block int age = 0;
    [fresh performBlockAndWait:^{
        age = [[ada valueForKey:@"age"] intValue];
    }];
    return age;
}

/* Two contexts read Ada, then both save at once, again and again: whatever
   the interleaving, one save wins and the other is refused.  shared puts
   both on one coordinator, where the context's check under the
   coordinator's lock decides; otherwise each has its own connection, as
   two processes would, and only the store's own check can. */
- (void)lockingRaceShared:(BOOL)shared
{
    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    NSPersistentStoreCoordinator *coordinator =
        shared ? [[self newContext] persistentStoreCoordinator] : nil;

    for (int round = 0; round < 10; round++) {
        NSArray *contexts = @[ [self lockingContextOn:coordinator],
                               [self lockingContextOn:coordinator] ];
        NSArray *people = @[ [self lockingAdaIn:contexts[0]], [self lockingAdaIn:contexts[1]] ];
        __block int wins = 0;
        __block int conflicts = 0;
        dispatch_group_t group = dispatch_group_create();

        for (int i = 0; i < 2; i++) {
            NSManagedObject *person = people[i];
            int age = 100 * round + i;

            dispatch_group_async(group, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                NSError *error = nil;
                BOOL saved = [self lockingSetAge:age of:person error:&error];

                @synchronized (self) {
                    if (saved)
                        wins += 1;
                    else if ([error code] == NSManagedObjectMergeError
                             || [error code] == NSPersistentStoreSaveConflictsError)
                        conflicts += 1;
                }
            });
        }
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
#if !OS_OBJECT_USE_OBJC
        dispatch_release(group);
#endif
        XCTAssertEqual(wins, 1, @"round %d", round);
        XCTAssertEqual(conflicts, 1, @"round %d: the loser is told of a conflict", round);
        (void)contexts;
    }
    XCTAssertEqualObjects([ada valueForKey:@"name"], @"Ada");
}

- (void)testConcurrentSavesOnASharedCoordinatorLetOneWin
{
    if (![self databaseAvailable]) return;
    [self lockingRaceShared:YES];
}

- (void)testConcurrentSavesOverSeparateConnectionsLetOneWin
{
    if (![self databaseAvailable]) return;
    [self lockingRaceShared:NO];
}

/* The merge policies that let a conflicting save through, on a shared
   coordinator.  Each answers the second save's age as stored, or 0 if the
   save was refused. */
- (int)lockingSecondSaveUnder:(id)mergePolicy
{
    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return 0;

    NSPersistentStoreCoordinator *coordinator = [[self newContext] persistentStoreCoordinator];
    NSManagedObjectContext *firstContext = [self lockingContextOn:coordinator];
    NSManagedObjectContext *secondContext = [self lockingContextOn:coordinator];
    [secondContext setMergePolicy:mergePolicy];
    NSManagedObject *first = [self lockingAdaIn:firstContext];
    NSManagedObject *second = [self lockingAdaIn:secondContext];

    NSError *error = nil;
    XCTAssertTrue([self lockingSetAge:40 of:first error:&error], @"first save: %@", error);
    error = nil;
    BOOL saved = [self lockingSetAge:50 of:second error:&error];
    XCTAssertTrue(saved, @"the policy should settle the conflict: %@", error);

    if (saved) {
        /* Settled: the second context now holds the row's version. */
        XCTAssertTrue([self lockingSetAge:60 of:second error:&error], @"a later save: %@", error);
    }
    XCTAssertEqualObjects([ada valueForKey:@"name"], @"Ada");
    return saved ? [self lockingStoredAge] : 0;
}

- (void)testObjectTrumpWritesOverAConflict
{
    if (![self databaseAvailable]) return;
    XCTAssertEqual([self lockingSecondSaveUnder:NSMergeByPropertyObjectTrumpMergePolicy], 60);
}

- (void)testOverwriteWritesOverAConflict
{
    if (![self databaseAvailable]) return;
    XCTAssertEqual([self lockingSecondSaveUnder:NSOverwriteMergePolicy], 60);
}

- (void)testStoreTrumpKeepsTheOtherSaveThenSaves
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    NSPersistentStoreCoordinator *coordinator = [[self newContext] persistentStoreCoordinator];
    NSManagedObjectContext *firstContext = [self lockingContextOn:coordinator];
    NSManagedObjectContext *secondContext = [self lockingContextOn:coordinator];
    [secondContext setMergePolicy:NSMergeByPropertyStoreTrumpMergePolicy];
    NSManagedObject *first = [self lockingAdaIn:firstContext];
    NSManagedObject *second = [self lockingAdaIn:secondContext];

    NSError *error = nil;
    XCTAssertTrue([self lockingSetAge:40 of:first error:&error], @"first save: %@", error);
    XCTAssertTrue([self lockingSetAge:50 of:second error:&error],
                  @"store trump should settle the conflict: %@", error);
    XCTAssertEqual([self lockingStoredAge], 40, @"the store's value trumps");
    XCTAssertEqualObjects([ada valueForKey:@"name"], @"Ada");
}

/* An update through the same store that read the row is not a conflict -
   the common case must not regress. */
- (void)testOrdinaryUpdateIsNotAConflict
{
    if (![self databaseAvailable]) return;

    NSManagedObject *ada = [self insertPersonNamed:@"Ada" age:36];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *read = [self personNamed:@"Ada" inContext:reopened];

    XCTAssertEqualObjects([read valueForKey:@"age"], @36);
    [read setValue:@37 forKey:@"age"];

    NSError *error = nil;
    XCTAssertTrue([reopened save:&error], @"save failed: %@", error);

    [read setValue:@38 forKey:@"age"];
    XCTAssertTrue([reopened save:&error], @"a second save through the same store failed: %@", error);

    XCTAssertEqualObjects([[self personNamed:@"Ada" inContext:[self newContext]] valueForKey:@"age"], @38);
    XCTAssertEqualObjects([ada valueForKey:@"name"], @"Ada");
}

/* -- persistent history ------------------------------------------------ */

/* History needs what no public API exposes - whether a request is a fetch or
   a purge, and what it is anchored to - so the store supports it against
   FreeCoreData only.  Built against Apple's CoreData these tests check that
   it is refused, rather than checking behavior that cannot be delivered
   there. */
- (BOOL)historySupported
{
    return [NSPersistentHistoryChangeRequest instancesRespondToSelector:@selector(isPurgeRequest)];
}

- (NSManagedObjectContext *)newHistoryTrackingContext
{
    NSMutableDictionary *options = [self.storeOptions mutableCopy];
    options[NSPersistentHistoryTrackingKey] = @YES;

    NSPersistentStoreCoordinator *coordinator =
        [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:self.model];
    NSError *error = nil;
    NSPersistentStore *store = [coordinator addPersistentStoreWithType:[self storeType]
                                                         configuration:nil
                                                                   URL:self.storeURL
                                                               options:options
                                                                 error:&error];

    XCTAssertNotNil(store, @"could not open a history-tracking store: %@", error);

    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] init];
    [context setPersistentStoreCoordinator:coordinator];

    return context;
}

- (void)testHistoryIsRefusedWithoutFreeCoreData
{
    if (![self databaseAvailable]) return;
    if ([self historySupported]) return;

    NSError *error = nil;
    id result = nil;

    @try {
        result = [self.context executeRequest:[NSPersistentHistoryChangeRequest fetchHistoryAfterDate:[NSDate distantPast]]
                                        error:&error];
    } @catch (NSException *exception) {
        result = nil;
    }

    XCTAssertNil(result);
}

- (void)testHistoryRecordsATransactionPerSave
{
    if (![self databaseAvailable] || ![self historySupported]) return;

    NSManagedObjectContext *context = [self newHistoryTrackingContext];

    NSManagedObject *ada = [NSEntityDescription insertNewObjectForEntityForName:@"Person"
                                                         inManagedObjectContext:context];
    [ada setValue:@"Ada" forKey:@"name"];

    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"save failed: %@", error);

    [ada setValue:@37 forKey:@"age"];
    XCTAssertTrue([context save:&error], @"save failed: %@", error);

    NSPersistentHistoryChangeRequest *request =
        [NSPersistentHistoryChangeRequest fetchHistoryAfterDate:[NSDate distantPast]];
    NSPersistentHistoryResult *result =
        (NSPersistentHistoryResult *)[context executeRequest:request error:&error];

    XCTAssertNotNil(result, @"history fetch failed: %@", error);

    NSArray *transactions = [result result];

    XCTAssertEqual([transactions count], (NSUInteger)2);

    NSPersistentHistoryTransaction *first = [transactions firstObject];
    NSPersistentHistoryTransaction *second = [transactions lastObject];

    XCTAssertEqual([[first changes] count], (NSUInteger)1);
    XCTAssertEqual([(NSPersistentHistoryChange *)[[first changes] firstObject] changeType],
                   NSPersistentHistoryChangeTypeInsert);
    XCTAssertEqual([(NSPersistentHistoryChange *)[[second changes] firstObject] changeType],
                   NSPersistentHistoryChangeTypeUpdate);
    XCTAssertEqualObjects([[[second changes] firstObject] changedObjectID], [ada objectID]);

    /* The update records which properties changed. */
    NSSet *updated = [(NSPersistentHistoryChange *)[[second changes] firstObject] updatedProperties];
    XCTAssertEqualObjects([[updated anyObject] name], @"age");
}

- (void)testHistoryFetchAfterTokenReturnsOnlyWhatIsNew
{
    if (![self databaseAvailable] || ![self historySupported]) return;

    NSManagedObjectContext *context = [self newHistoryTrackingContext];
    NSError *error = nil;

    [[NSEntityDescription insertNewObjectForEntityForName:@"Person" inManagedObjectContext:context]
        setValue:@"Ada" forKey:@"name"];
    XCTAssertTrue([context save:&error], @"save failed: %@", error);

    /* The coordinator collects this from the store itself. */
    NSPersistentHistoryToken *token =
        [[context persistentStoreCoordinator] currentPersistentHistoryTokenFromStores:nil];

    XCTAssertNotNil(token, @"the store did not report a history position");

    [[NSEntityDescription insertNewObjectForEntityForName:@"Person" inManagedObjectContext:context]
        setValue:@"Grace" forKey:@"name"];
    XCTAssertTrue([context save:&error], @"save failed: %@", error);

    NSPersistentHistoryResult *result = (NSPersistentHistoryResult *)
        [context executeRequest:[NSPersistentHistoryChangeRequest fetchHistoryAfterToken:token]
                          error:&error];

    XCTAssertNotNil(result, @"history fetch failed: %@", error);

    NSArray *transactions = [result result];

    XCTAssertEqual([transactions count], (NSUInteger)1, @"only the save after the token should come back");
    XCTAssertEqual([[[transactions firstObject] changes] count], (NSUInteger)1);
}

- (void)testHistoryPurgeRemovesOlderTransactions
{
    if (![self databaseAvailable] || ![self historySupported]) return;

    NSManagedObjectContext *context = [self newHistoryTrackingContext];
    NSError *error = nil;

    [[NSEntityDescription insertNewObjectForEntityForName:@"Person" inManagedObjectContext:context]
        setValue:@"Ada" forKey:@"name"];
    XCTAssertTrue([context save:&error], @"save failed: %@", error);

    NSPersistentHistoryToken *token =
        [[context persistentStoreCoordinator] currentPersistentHistoryTokenFromStores:nil];

    [[NSEntityDescription insertNewObjectForEntityForName:@"Person" inManagedObjectContext:context]
        setValue:@"Grace" forKey:@"name"];
    XCTAssertTrue([context save:&error], @"save failed: %@", error);

    /* A purge is a different request from a fetch, which is the whole
       reason this feature needs FreeCoreData. */
    id purged = [context executeRequest:[NSPersistentHistoryChangeRequest deleteHistoryBeforeToken:token]
                                  error:&error];

    XCTAssertNotNil(purged, @"history purge failed: %@", error);

    NSPersistentHistoryResult *remaining = (NSPersistentHistoryResult *)
        [context executeRequest:[NSPersistentHistoryChangeRequest fetchHistoryAfterDate:[NSDate distantPast]]
                          error:&error];

    /* "Before" is exclusive: the anchor's own transaction survives. */
    XCTAssertEqual([[remaining result] count], (NSUInteger)2);

    NSPersistentHistoryToken *later =
        [[context persistentStoreCoordinator] currentPersistentHistoryTokenFromStores:nil];

    XCTAssertNotNil([context executeRequest:[NSPersistentHistoryChangeRequest deleteHistoryBeforeToken:later]
                                      error:&error]);

    remaining = (NSPersistentHistoryResult *)
        [context executeRequest:[NSPersistentHistoryChangeRequest fetchHistoryAfterDate:[NSDate distantPast]]
                          error:&error];

    XCTAssertEqual([[remaining result] count], (NSUInteger)1, @"only the last transaction should be left");
}

- (void)testHistoryRecordsBatchOperations
{
    if (![self databaseAvailable] || ![self historySupported]) return;

    NSManagedObjectContext *context = [self newHistoryTrackingContext];
    NSError *error = nil;

    NSBatchInsertRequest *insert =
        [[NSBatchInsertRequest alloc] initWithEntityName:@"Person"
                                                 objects:@[ @{ @"name" : @"Ada" }, @{ @"name" : @"Grace" } ]];

    XCTAssertNotNil([context executeRequest:insert error:&error], @"batch insert failed: %@", error);

    NSPersistentHistoryResult *result = (NSPersistentHistoryResult *)
        [context executeRequest:[NSPersistentHistoryChangeRequest fetchHistoryAfterDate:[NSDate distantPast]]
                          error:&error];

    XCTAssertNotNil(result, @"history fetch failed: %@", error);

    NSArray *transactions = [result result];

    XCTAssertEqual([transactions count], (NSUInteger)1, @"a batch insert is one transaction");
    XCTAssertEqual([[[transactions firstObject] changes] count], (NSUInteger)2);
}

- (void)testHistoryResultTypes
{
    if (![self databaseAvailable] || ![self historySupported]) return;

    NSManagedObjectContext *context = [self newHistoryTrackingContext];
    NSError *error = nil;

    NSManagedObject *ada = [NSEntityDescription insertNewObjectForEntityForName:@"Person"
                                                         inManagedObjectContext:context];
    [ada setValue:@"Ada" forKey:@"name"];
    XCTAssertTrue([context save:&error], @"save failed: %@", error);

    NSPersistentHistoryChangeRequest *request =
        [NSPersistentHistoryChangeRequest fetchHistoryAfterDate:[NSDate distantPast]];

    [request setResultType:NSPersistentHistoryResultTypeCount];
    XCTAssertEqualObjects([(NSPersistentHistoryResult *)[context executeRequest:request error:&error] result], @1);

    [request setResultType:NSPersistentHistoryResultTypeObjectIDs];
    NSArray *objectIDs = [(NSPersistentHistoryResult *)[context executeRequest:request error:&error] result];
    XCTAssertEqualObjects([objectIDs firstObject], [ada objectID]);

    [request setResultType:NSPersistentHistoryResultTypeChangesOnly];
    NSArray *changes = [(NSPersistentHistoryResult *)[context executeRequest:request error:&error] result];
    XCTAssertEqual([changes count], (NSUInteger)1);
    XCTAssertEqual([(NSPersistentHistoryChange *)[changes firstObject] changeType],
                   NSPersistentHistoryChangeTypeInsert);
}

- (void)testHistoryIsRefusedWhenTrackingIsOff
{
    if (![self databaseAvailable] || ![self historySupported]) return;

    /* self.context is the plain store from -setUp, with no tracking. */
    NSError *error = nil;
    id result = [self.context executeRequest:[NSPersistentHistoryChangeRequest fetchHistoryAfterDate:[NSDate distantPast]]
                                       error:&error];

    XCTAssertNil(result);
    XCTAssertNotNil(error);
}

/* -- siblings sharing a relationship name -------------------------------- */

/* Two sibling entities each declaring a to-one "unit" to Unit, with an
   inverse of its own: their root's table holds both in one column, and
   each keeps its own destination and inverse. */
static NSManagedObjectModel *CDSQLSiblingsModel(BOOL ordered)
{
    NSEntityDescription *unit = [[NSEntityDescription alloc] init];
    NSEntityDescription *event = [[NSEntityDescription alloc] init];
    NSEntityDescription *metered = [[NSEntityDescription alloc] init];
    NSEntityDescription *income = [[NSEntityDescription alloc] init];
    [unit setName:@"Unit"];
    [event setName:@"Event"];
    [metered setName:@"Metered"];
    [income setName:@"Income"];
    for (NSEntityDescription *entity in @[ unit, event, metered, income ])
        [entity setManagedObjectClassName:@"NSManagedObject"];

    NSMutableArray *relationships = [NSMutableArray array];
    for (NSString *name in @[ @"unit", @"meteredEvents", @"unit", @"incomes" ]) {
        NSRelationshipDescription *relationship = [[NSRelationshipDescription alloc] init];
        BOOL toMany = ![name isEqualToString:@"unit"];
        [relationship setName:name];
        [relationship setMinCount:0];
        [relationship setMaxCount:toMany ? 0 : 1];
        [relationship setOptional:YES];
        [relationship setOrdered:toMany && ordered];
        [relationships addObject:relationship];
    }
    NSRelationshipDescription *meteredUnit = relationships[0], *meteredEvents = relationships[1];
    NSRelationshipDescription *incomeUnit = relationships[2], *incomes = relationships[3];
    [meteredUnit setDestinationEntity:unit];
    [meteredEvents setDestinationEntity:metered];
    [meteredUnit setInverseRelationship:meteredEvents];
    [meteredEvents setInverseRelationship:meteredUnit];
    [incomeUnit setDestinationEntity:unit];
    [incomes setDestinationEntity:income];
    [incomeUnit setInverseRelationship:incomes];
    [incomes setInverseRelationship:incomeUnit];

    NSAttributeDescription *name = [[NSAttributeDescription alloc] init];
    [name setName:@"name"];
    [name setAttributeType:NSStringAttributeType];
    [name setOptional:YES];
    NSAttributeDescription *note = [[NSAttributeDescription alloc] init];
    [note setName:@"note"];
    [note setAttributeType:NSStringAttributeType];
    [note setOptional:YES];

    [unit setProperties:@[ name, meteredEvents, incomes ]];
    [event setProperties:@[ note ]];
    [metered setProperties:@[ meteredUnit ]];
    [income setProperties:@[ incomeUnit ]];
    [event setSubentities:@[ metered, income ]];

    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ unit, event, metered, income ]];
    return model;
}

- (NSManagedObjectContext *)siblingsContext:(BOOL)ordered
{
    NSPersistentStoreCoordinator *coordinator =
        [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:CDSQLSiblingsModel(ordered)];
    NSMutableDictionary *options = [self.storeOptions mutableCopy];
    NSError *error = nil;

    options[[self schemaNameOptionKey]] = [NSString stringWithFormat:@"%@_sib", self.storeOptions[[self schemaNameOptionKey]]];
    XCTAssertNotNil([coordinator addPersistentStoreWithType:[self storeType] configuration:nil
                                                        URL:self.storeURL options:options error:&error], @"%@", error);

    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] init];
    [context setPersistentStoreCoordinator:coordinator];
    return context;
}

- (void)destroySiblingsSchema
{
    NSString *schema = [NSString stringWithFormat:@"%@_sib", self.storeOptions[[self schemaNameOptionKey]]];

    [[self storeClass] destroyStoreAtURL:self.storeURL options:@{ [self schemaNameOptionKey] : schema } error:NULL];
}

/* km and mi, by name. */
- (NSArray *)siblingUnitsIn:(NSManagedObjectContext *)context predicate:(NSPredicate *)predicate
{
    NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:@"Unit"];
    [fetch setPredicate:predicate];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]];
    return [context executeFetchRequest:fetch error:NULL];
}

static NSArray *CDSQLSiblingNotes(id members)
{
    if ([members isKindOfClass:[NSOrderedSet class]])
        return [[members array] valueForKey:@"note"];
    return [[[members allObjects] valueForKey:@"note"] sortedArrayUsingSelector:@selector(compare:)];
}

- (void)assertSiblingUnits:(NSArray *)units metered:(NSArray *)metered incomes:(NSArray *)incomes ordered:(BOOL)ordered
{
    XCTAssertEqual([units count], (NSUInteger)2);
    if ([units count] != 2)
        return;
    for (NSUInteger i = 0; i < 2; i++) {
        XCTAssertEqualObjects(CDSQLSiblingNotes([units[i] valueForKey:@"meteredEvents"]), metered[i], @"%@ metered%@", [units[i] valueForKey:@"name"], ordered ? @", ordered" : @"");
        XCTAssertEqualObjects(CDSQLSiblingNotes([units[i] valueForKey:@"incomes"]), incomes[i], @"%@ incomes%@", [units[i] valueForKey:@"name"], ordered ? @", ordered" : @"");
    }
}

- (void)assertSiblingsKeepTheirRelationshipsOfOneName:(BOOL)ordered
{
    [self destroySiblingsSchema];

    NSManagedObjectContext *context = [self siblingsContext:ordered];
    NSManagedObject *km = [NSEntityDescription insertNewObjectForEntityForName:@"Unit" inManagedObjectContext:context];
    NSManagedObject *mi = [NSEntityDescription insertNewObjectForEntityForName:@"Unit" inManagedObjectContext:context];
    [km setValue:@"km" forKey:@"name"];
    [mi setValue:@"mi" forKey:@"name"];
    NSArray *made = @[ @[ @"Metered", @"a", km ], @[ @"Income", @"b", km ], @[ @"Income", @"c", mi ], @[ @"Metered", @"d", mi ] ];
    for (NSArray *spec in made) {
        NSManagedObject *event = [NSEntityDescription insertNewObjectForEntityForName:spec[0] inManagedObjectContext:context];
        [event setValue:spec[1] forKey:@"note"];
        [event setValue:spec[2] forKey:@"unit"];
    }
    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"%@", error);

    context = [self siblingsContext:ordered];
    NSArray *units = [self siblingUnitsIn:context predicate:nil];
    [self assertSiblingUnits:units metered:@[ @[ @"a" ], @[ @"d" ] ] incomes:@[ @[ @"b" ], @[ @"c" ] ] ordered:ordered];
    if ([units count] != 2)
        return;

    /* b moves to mi: only b leaves km.  a leaves km's metered events. */
    NSManagedObject *b = [[[units[0] valueForKey:@"incomes"] objectEnumerator] nextObject];
    [b setValue:units[1] forKey:@"unit"];
    NSManagedObject *a = [[[units[0] valueForKey:@"meteredEvents"] objectEnumerator] nextObject];
    [a setValue:nil forKey:@"unit"];
    XCTAssertTrue([context save:&error], @"%@", error);

    context = [self siblingsContext:ordered];
    units = [self siblingUnitsIn:context predicate:nil];
    NSArray *miIncomes = ordered ? @[ @"c", @"b" ] : @[ @"b", @"c" ];
    [self assertSiblingUnits:units metered:@[ @[], @[ @"d" ] ] incomes:@[ @[], miIncomes ] ordered:ordered];

    NSFetchRequest *events = [NSFetchRequest fetchRequestWithEntityName:@"Event"];
    [events setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"note" ascending:YES] ]];
    NSArray *all = [context executeFetchRequest:events error:&error];
    XCTAssertEqualObjects([all valueForKeyPath:@"unit.name"], (@[ [NSNull null], @"mi", @"mi", @"mi" ]));

    /* Predicates through each sibling's inverse find only its own rows. */
    XCTAssertEqualObjects([[self siblingUnitsIn:context predicate:[NSPredicate predicateWithFormat:@"ANY incomes.note == 'b'"]] valueForKey:@"name"], @[ @"mi" ]);
    XCTAssertEqualObjects([[self siblingUnitsIn:context predicate:[NSPredicate predicateWithFormat:@"ANY meteredEvents.note == 'b'"]] valueForKey:@"name"], @[]);
    XCTAssertEqualObjects([[self siblingUnitsIn:context predicate:[NSPredicate predicateWithFormat:@"meteredEvents.@count == 1 AND incomes.@count == 2"]] valueForKey:@"name"], @[ @"mi" ]);

    [self destroySiblingsSchema];
}

- (void)testSiblingsKeepTheirRelationshipsOfOneName
{
    [self assertSiblingsKeepTheirRelationshipsOfOneName:NO];
    [self assertSiblingsKeepTheirRelationshipsOfOneName:YES];
}

/* -- siblings' properties of one name: columns of their own -------------- */

/* Three siblings each declaring a to-one "unit" and an attribute "note"
   - a string in Ant and Cat, a number in Bee - declared out of name order;
   Ant's and Bee's units have ordered inverses. */
static NSManagedObjectModel *CDSQLSiblingColumnsModel(void)
{
    NSEntityDescription *unit = [[NSEntityDescription alloc] init];
    NSEntityDescription *root = [[NSEntityDescription alloc] init];
    NSEntityDescription *cat = [[NSEntityDescription alloc] init];
    NSEntityDescription *ant = [[NSEntityDescription alloc] init];
    NSEntityDescription *bee = [[NSEntityDescription alloc] init];
    NSMutableArray *inverses = [NSMutableArray array];

    [unit setName:@"Unit"];
    [root setName:@"Root"];
    [cat setName:@"Cat"];
    [ant setName:@"Ant"];
    [bee setName:@"Bee"];
    for (NSEntityDescription *entity in @[ unit, root, cat, ant, bee ])
        [entity setManagedObjectClassName:@"NSManagedObject"];

    for (NSEntityDescription *sibling in @[ cat, ant, bee ]) {
        NSRelationshipDescription *toUnit = [[NSRelationshipDescription alloc] init];
        NSRelationshipDescription *members = [[NSRelationshipDescription alloc] init];
        NSAttributeDescription *note = [[NSAttributeDescription alloc] init];

        [toUnit setName:@"unit"];
        [toUnit setMinCount:0];
        [toUnit setMaxCount:1];
        [toUnit setOptional:YES];
        [toUnit setDestinationEntity:unit];
        [members setName:[[sibling name] lowercaseString]];
        [members setMinCount:0];
        [members setMaxCount:0];
        [members setOptional:YES];
        [members setOrdered:sibling != cat];
        [members setDestinationEntity:sibling];
        [toUnit setInverseRelationship:members];
        [members setInverseRelationship:toUnit];
        [inverses addObject:members];
        [note setName:@"note"];
        [note setAttributeType:sibling == bee ? NSInteger64AttributeType : NSStringAttributeType];
        [note setOptional:YES];
        [sibling setProperties:@[ toUnit, note ]];
    }

    NSAttributeDescription *base = [[NSAttributeDescription alloc] init];
    [base setName:@"base"];
    [base setAttributeType:NSStringAttributeType];
    [base setOptional:YES];
    [root setProperties:@[ base ]];
    [root setSubentities:@[ cat, ant, bee ]];
    [unit setProperties:inverses];

    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ unit, root, cat, ant, bee ]];
    return model;
}

/* The siblings' model and a new entity, Tag, its tags many to many with
   the units (a join table, of an entity the store does not have yet), and
   a bee's favourite tag (a new column, and its index, on a table it has). */
static NSManagedObjectModel *CDSQLSiblingColumnsModelWithTags(void)
{
    NSManagedObjectModel *model = CDSQLSiblingColumnsModel();
    NSEntityDescription *unit = [[model entitiesByName] objectForKey:@"Unit"];
    NSEntityDescription *tag = [[NSEntityDescription alloc] init];
    NSRelationshipDescription *tags = [[NSRelationshipDescription alloc] init];
    NSRelationshipDescription *units = [[NSRelationshipDescription alloc] init];
    NSAttributeDescription *label = [[NSAttributeDescription alloc] init];

    [tag setName:@"Tag"];
    [tag setManagedObjectClassName:@"NSManagedObject"];
    [label setName:@"label"];
    [label setAttributeType:NSStringAttributeType];
    [label setOptional:YES];
    [tags setName:@"tags"];
    [tags setMinCount:0];
    [tags setMaxCount:0];
    [tags setOptional:YES];
    [tags setDestinationEntity:tag];
    [units setName:@"units"];
    [units setMinCount:0];
    [units setMaxCount:0];
    [units setOptional:YES];
    [units setDestinationEntity:unit];
    [tags setInverseRelationship:units];
    [units setInverseRelationship:tags];
    NSEntityDescription *bee = [[model entitiesByName] objectForKey:@"Bee"];
    NSRelationshipDescription *favourite = [[NSRelationshipDescription alloc] init];
    NSRelationshipDescription *fans = [[NSRelationshipDescription alloc] init];
    [favourite setName:@"favourite"];
    [favourite setMinCount:0];
    [favourite setMaxCount:1];
    [favourite setOptional:YES];
    [favourite setDestinationEntity:tag];
    [fans setName:@"fans"];
    [fans setMinCount:0];
    [fans setMaxCount:0];
    [fans setOptional:YES];
    [fans setDestinationEntity:bee];
    [favourite setInverseRelationship:fans];
    [fans setInverseRelationship:favourite];
    [bee setProperties:[[bee properties] arrayByAddingObject:favourite]];
    [tag setProperties:@[ label, units, fans ]];
    [unit setProperties:[[unit properties] arrayByAddingObject:tags]];
    [model setEntities:[[model entities] arrayByAddingObject:tag]];
    return model;
}

- (NSManagedObjectContext *)siblingColumnsContext
{
    return [self siblingColumnsContextOfModel:CDSQLSiblingColumnsModel() options:nil];
}

- (NSManagedObjectContext *)siblingColumnsContextOfModel:(NSManagedObjectModel *)model options:(NSDictionary *)extra
{
    NSPersistentStoreCoordinator *coordinator =
        [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    NSMutableDictionary *options = [self.storeOptions mutableCopy];
    NSError *error = nil;

    [options addEntriesFromDictionary:extra ?: @{}];

    options[[self schemaNameOptionKey]] = [NSString stringWithFormat:@"%@_col", self.storeOptions[[self schemaNameOptionKey]]];
    XCTAssertNotNil([coordinator addPersistentStoreWithType:[self storeType] configuration:nil
                                                        URL:self.storeURL options:options error:&error], @"%@", error);

    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] init];
    [context setPersistentStoreCoordinator:coordinator];
    return context;
}

- (void)destroySiblingColumnsSchema
{
    NSString *schema = [NSString stringWithFormat:@"%@_col", self.storeOptions[[self schemaNameOptionKey]]];

    [[self storeClass] destroyStoreAtURL:self.storeURL options:@{ [self schemaNameOptionKey] : schema } error:NULL];
}

- (void)fillSiblingColumns
{
    NSManagedObjectContext *context = [self siblingColumnsContext];
    NSManagedObject *unit = [NSEntityDescription insertNewObjectForEntityForName:@"Unit" inManagedObjectContext:context];

    for (NSString *name in @[ @"Cat", @"Ant", @"Bee" ])
        for (NSString *suffix in @[ @"1", @"2" ]) {
            NSManagedObject *object = [NSEntityDescription insertNewObjectForEntityForName:name inManagedObjectContext:context];
            [object setValue:[name stringByAppendingString:suffix] forKey:@"base"];
            [object setValue:[name isEqualToString:@"Bee"] ? (id)@([suffix intValue] * 10) : [name stringByAppendingString:suffix] forKey:@"note"];
            [object setValue:unit forKey:@"unit"];
        }
    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"%@", error);
}

/* A column's values in a sibling's rows, by base: "-" for NULL, or the
   error when there is no such column. */
- (NSArray *)siblingColumn:(NSString *)column ofEntity:(NSString *)entityName inContext:(NSManagedObjectContext *)context
{
    id<CDSQLStoreCatalogue> store = (id)[[[context persistentStoreCoordinator] persistentStores] firstObject];
    NSError *error = nil;
    NSString *sql = [NSString stringWithFormat:@"SELECT \"%@\" FROM \"ZROOT\" WHERE \"Z_ENT\" = (SELECT \"Z_ENT\" FROM \"Z_PRIMARYKEY\" WHERE \"Z_NAME\" = $1) ORDER BY \"ZBASE\"", column];
    id<CDSQLCatalogueRows> rows = [store execute:sql parameters:@[ entityName ] error:&error];
    NSMutableArray *values = [NSMutableArray array];

    if (rows == nil)
        return @[ @"no column" ];
    for (NSUInteger row = 0; row < [rows rowCount]; row++)
        [values addObject:[rows isNullAtRow:row column:0] ? @"-" : [rows stringAtRow:row column:0]];
    return values;
}

- (void)assertSiblingColumnsInContext:(NSManagedObjectContext *)context label:(NSString *)label
{
    NSArray *expected = @[ @[ @"Ant", @"ZUNIT", @"ZNOTE", @"Z_FOK_UNIT" ],
                           @[ @"Bee", @"ZUNIT1", @"ZNOTE1", @"Z_FOK_UNIT1" ],
                           @[ @"Cat", @"ZUNIT2", @"ZNOTE2", @"" ] ];

    for (NSArray *row in expected) {
        for (NSString *column in @[ @"ZUNIT", @"ZUNIT1", @"ZUNIT2" ]) {
            NSArray *values = [self siblingColumn:column ofEntity:row[0] inContext:context];
            XCTAssertEqual([values count], (NSUInteger)2, @"%@: %@ %@: %@", label, row[0], column, values);
            XCTAssertEqual([values containsObject:@"-"], ![column isEqualToString:row[1]], @"%@: %@ %@: %@", label, row[0], column, values);
        }
        NSArray *notes = [row[0] isEqualToString:@"Bee"] ? @[ @"10", @"20" ]
                         : @[ [row[0] stringByAppendingString:@"1"], [row[0] stringByAppendingString:@"2"] ];
        XCTAssertEqualObjects([self siblingColumn:row[2] ofEntity:row[0] inContext:context], notes, @"%@: %@ %@", label, row[0], row[2]);
        if ([row[3] length] > 0) {
            NSArray *order = [self siblingColumn:row[3] ofEntity:row[0] inContext:context];
            XCTAssertEqual([order count], (NSUInteger)2, @"%@: %@ %@: %@", label, row[0], row[3], order);
            if ([order count] == 2)
                XCTAssertLessThan([order[0] longLongValue], [order[1] longLongValue], @"%@: %@ %@: %@", label, row[0], row[3], order);
        }
    }

    NSFetchRequest *units = [NSFetchRequest fetchRequestWithEntityName:@"Unit"];
    NSArray *found = [context executeFetchRequest:units error:NULL];
    XCTAssertEqual([found count], (NSUInteger)1, @"%@", label);
    if ([found count] != 1)
        return;
    XCTAssertEqualObjects([[[found[0] valueForKey:@"ant"] array] valueForKey:@"note"], (@[ @"Ant1", @"Ant2" ]), @"%@", label);
    XCTAssertEqualObjects([[[found[0] valueForKey:@"bee"] array] valueForKey:@"note"], (@[ @10, @20 ]), @"%@", label);
    XCTAssertEqualObjects([[[[found[0] valueForKey:@"cat"] allObjects] valueForKey:@"note"] sortedArrayUsingSelector:@selector(compare:)],
                          (@[ @"Cat1", @"Cat2" ]), @"%@", label);

    NSFetchRequest *bees = [NSFetchRequest fetchRequestWithEntityName:@"Bee"];
    [bees setPredicate:[NSPredicate predicateWithFormat:@"note > 15"]];
    XCTAssertEqualObjects([[context executeFetchRequest:bees error:NULL] valueForKey:@"base"], @[ @"Bee2" ], @"%@", label);
}

/* As Apple's store names them: the first sibling by name takes ZUNIT and
   ZNOTE, each later one the next suffix; an ordered to-many's order sits
   beside its foreign key, named after it. */
- (void)testSiblingsPropertiesOfOneNameHaveColumnsOfTheirOwn
{
    [self destroySiblingColumnsSchema];
    [self fillSiblingColumns];
    [self assertSiblingColumnsInContext:[self siblingColumnsContext] label:@"made"];
    [self destroySiblingColumnsSchema];
}

/* The siblings' store made as one made before they had columns of their
   own: one ZUNIT and one ZNOTE for all of them, an ordered to-many's order
   in Z_FOK_<to-many>. */
- (void)shareSiblingColumns
{
    NSManagedObjectContext *context = [self siblingColumnsContext];
    id<CDSQLStoreCatalogue> store = (id)[[[context persistentStoreCoordinator] persistentStores] firstObject];
    for (NSString *sql in @[ @"UPDATE \"ZROOT\" SET \"ZUNIT\" = COALESCE(\"ZUNIT\", \"ZUNIT1\", \"ZUNIT2\"), \"ZNOTE\" = COALESCE(\"ZNOTE\", \"ZNOTE2\")",
                             @"UPDATE \"ZROOT\" SET \"ZNOTE\" = CAST(\"ZNOTE1\" AS CHAR(20)) WHERE \"ZNOTE1\" IS NOT NULL",
                             @"ALTER TABLE \"ZROOT\" DROP COLUMN \"ZUNIT1\"", @"ALTER TABLE \"ZROOT\" DROP COLUMN \"ZUNIT2\"",
                             @"ALTER TABLE \"ZROOT\" DROP COLUMN \"ZNOTE1\"", @"ALTER TABLE \"ZROOT\" DROP COLUMN \"ZNOTE2\"",
                             @"ALTER TABLE \"ZROOT\" RENAME COLUMN \"Z_FOK_UNIT\" TO \"Z_FOK_ANT\"",
                             @"ALTER TABLE \"ZROOT\" RENAME COLUMN \"Z_FOK_UNIT1\" TO \"Z_FOK_BEE\"" ]) {
        NSError *error = nil;
        XCTAssertNotNil([store execute:sql parameters:nil error:&error], @"%@: %@", sql, error);
    }
    XCTAssertEqualObjects([self siblingColumn:@"ZUNIT1" ofEntity:@"Bee" inContext:context], @[ @"no column" ]);
}

/* A store made before siblings' properties had columns of their own - one
   ZUNIT and one ZNOTE for all of them, an ordered to-many's order in
   Z_FOK_<to-many> - gets them when it is opened, each with its own
   entities' values. */
- (void)testAStoreWithSiblingsSharingAColumnIsGivenTheirOwn
{
    [self destroySiblingColumnsSchema];
    [self fillSiblingColumns];
    [self shareSiblingColumns];

    NSManagedObjectContext *context = [self siblingColumnsContext];
    [self assertSiblingColumnsInContext:context label:@"upgraded"];
    XCTAssertEqualObjects([self siblingColumn:@"ZNOTE" ofEntity:@"Bee" inContext:context], (@[ @"-", @"-" ]));

    /* And it goes on as one made so. */
    NSFetchRequest *bees = [NSFetchRequest fetchRequestWithEntityName:@"Bee"];
    [bees setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"base" ascending:YES] ]];
    NSArray *found = [context executeFetchRequest:bees error:NULL];
    if ([found count] == 2) {
        [found[0] setValue:@30 forKey:@"note"];
        NSError *error = nil;
        XCTAssertTrue([context save:&error], @"%@", error);
        XCTAssertEqualObjects([self siblingColumn:@"ZNOTE1" ofEntity:@"Bee" inContext:context], (@[ @"30", @"20" ]));
    }
    [self destroySiblingColumnsSchema];
}

/* Such a store opened with a model that adds an entity, a many-to-many
   to it and a new column, migrated in place: its columns are given first,
   with no indexes, which the migration makes at its end along with the
   new entity, its join table and the new column. (Indexing at the upgrade
   indexed the new model's join table, Z_0..., of an entity with no Z_ENT
   yet, and its new column, before the migration had made either.) */
- (void)testAStoreWithSharedColumnsMigratesToANewManyToMany
{
    [self destroySiblingColumnsSchema];
    [self fillSiblingColumns];
    [self shareSiblingColumns];

    NSManagedObjectContext *context = [self siblingColumnsContextOfModel:CDSQLSiblingColumnsModelWithTags()
                                                                 options:@{ [self migrateSchemaOptionKey] : @YES }];
    [self assertSiblingColumnsInContext:context label:@"migrated"];
    NSArray *units = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Unit"] error:NULL];
    XCTAssertEqual([units count], (NSUInteger)1);
    NSManagedObject *tag = [NSEntityDescription insertNewObjectForEntityForName:@"Tag" inManagedObjectContext:context];
    [tag setValue:@"spare" forKey:@"label"];
    [tag setValue:[NSSet setWithArray:units] forKey:@"units"];
    NSFetchRequest *bees = [NSFetchRequest fetchRequestWithEntityName:@"Bee"];
    NSArray *found = [context executeFetchRequest:bees error:NULL];
    XCTAssertEqual([found count], (NSUInteger)2);
    [[found firstObject] setValue:tag forKey:@"favourite"];
    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"%@", error);

    context = [self siblingColumnsContextOfModel:CDSQLSiblingColumnsModelWithTags() options:nil];
    units = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Unit"] error:NULL];
    XCTAssertEqualObjects([[[[units firstObject] valueForKey:@"tags"] allObjects] valueForKey:@"label"], @[ @"spare" ]);
    NSArray *tags = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Tag"] error:NULL];
    XCTAssertEqual([[[tags firstObject] valueForKey:@"fans"] count], (NSUInteger)1);
    [self destroySiblingColumnsSchema];
}

/* The names of the indexes on the units' foreign keys. */
- (NSArray *)siblingUnitIndexesInContext:(NSManagedObjectContext *)context
{
    id<CDSQLStoreCatalogue> store = (id)[[[context persistentStoreCoordinator] persistentStores] firstObject];
    NSError *error = nil;
    id<CDSQLCatalogueRows> rows = [store execute:[store indexesInSchemaSQL] parameters:nil error:&error];
    NSMutableArray *names = [NSMutableArray array];

    XCTAssertNotNil(rows, @"%@", error);
    for (NSUInteger row = 0; row < [rows rowCount]; row++) {
        NSString *name = [[rows stringAtRow:row column:0] uppercaseString];
        if ([name hasPrefix:@"ZROOT_ZUNIT"])
            [names addObject:name];
    }
    return [names sortedArrayUsingSelector:@selector(compare:)];
}

/* Such a store opened with a newer model and no migration, which is
   refused after its columns are given (on MySQL, where DDL commits, they
   stay), then with its own: it has the indexes of those columns all the
   same. */
- (void)testAStoreUpgradedByAnOpenThatFailedIsIndexed
{
    [self destroySiblingColumnsSchema];
    [self fillSiblingColumns];
    NSArray *made = [self siblingUnitIndexesInContext:[self siblingColumnsContext]];
    XCTAssertEqualObjects(made, (@[ @"ZROOT_ZUNIT1_INDEX", @"ZROOT_ZUNIT2_INDEX", @"ZROOT_ZUNIT_INDEX" ]));
    [self shareSiblingColumns];

    NSPersistentStoreCoordinator *coordinator =
        [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:CDSQLSiblingColumnsModelWithTags()];
    NSMutableDictionary *options = [self.storeOptions mutableCopy];
    NSError *error = nil;

    options[[self schemaNameOptionKey]] = [NSString stringWithFormat:@"%@_col", self.storeOptions[[self schemaNameOptionKey]]];
    XCTAssertNil([coordinator addPersistentStoreWithType:[self storeType] configuration:nil URL:self.storeURL options:options error:&error]);
    XCTAssertEqual([error code], (NSInteger)NSPersistentStoreIncompatibleVersionHashError, @"%@", error);
    coordinator = nil;

    NSManagedObjectContext *context = [self siblingColumnsContext];
    [self assertSiblingColumnsInContext:context label:@"upgraded"];
    XCTAssertEqualObjects([self siblingUnitIndexesInContext:context], made);
    [self destroySiblingColumnsSchema];
}

/* -- arrays of values -------------------------------------------------- */

/* A Bag: a name, and an array of values of each element type - Transformable
   attributes marked with the element type (CDArrayElementType), which the
   SQL stores keep as JSON and ask inside, and Apple's Core Data ignores. */
static NSDictionary *CDSQLArrayAttributes(void)
{
    return @{ @"tags" : @"String", @"counts" : @"Integer 64", @"smalls" : @"Integer 16",
              @"scores" : @"Double", @"ratios" : @"Float", @"amounts" : @"Decimal",
              @"flags" : @"Boolean", @"days" : @"Date", @"ids" : @"UUID" };
}

static NSManagedObjectModel *CDSQLArrayModel(BOOL marked)
{
    NSEntityDescription *bag = [[NSEntityDescription alloc] init];
    [bag setName:@"Bag"];
    [bag setManagedObjectClassName:@"NSManagedObject"];

    NSAttributeDescription *name = [[NSAttributeDescription alloc] init];
    [name setName:@"name"];
    [name setAttributeType:NSStringAttributeType];
    [name setOptional:YES];

    NSMutableArray *properties = [NSMutableArray arrayWithObject:name];
    NSDictionary *arrays = CDSQLArrayAttributes();

    for (NSString *key in [[arrays allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        NSAttributeDescription *attribute = [[NSAttributeDescription alloc] init];
        [attribute setName:key];
        [attribute setAttributeType:NSTransformableAttributeType];
        [attribute setOptional:YES];
        if (marked)
            [attribute setUserInfo:@{ @"CDArrayElementType" : arrays[key] }];
        [properties addObject:attribute];
    }
    [bag setProperties:properties];

    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ bag ]];
    return model;
}

/* The store's schema made again for a model of Bags. */
- (void)useArrayModel
{
    self.context = nil;
    NSError *error = nil;
    XCTAssertTrue([[self storeClass] destroyStoreAtURL:self.storeURL options:self.storeOptions error:&error], @"%@", error);
    self.model = CDSQLArrayModel(YES);
    self.context = [self newContext];
}

- (NSManagedObject *)insertBagNamed:(NSString *)name values:(NSDictionary *)values inContext:(NSManagedObjectContext *)context
{
    NSManagedObject *bag = [NSEntityDescription insertNewObjectForEntityForName:@"Bag" inManagedObjectContext:context];
    [bag setValue:name forKey:@"name"];
    for (NSString *key in values)
        [bag setValue:(values[key] == [NSNull null]) ? nil : values[key] forKey:key];
    return bag;
}

- (NSArray *)bagsWithPredicate:(NSPredicate *)predicate inContext:(NSManagedObjectContext *)context
{
    NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:@"Bag"];
    [fetch setPredicate:predicate];
    NSError *error = nil;
    NSArray *result = [context executeFetchRequest:fetch error:&error];
    XCTAssertNotNil(result, @"%@: %@", predicate, error);
    return result;
}

/* What a fetch with the predicate answers is what the predicate holds for
   among all the rows, evaluated in memory; and, where translated says so,
   the store answers it in the database whole. */
- (void)assertBagPredicate:(NSString *)format arguments:(NSArray *)arguments translated:(BOOL)translated inContext:(NSManagedObjectContext *)context
{
    NSPredicate *predicate = [NSPredicate predicateWithFormat:format argumentArray:arguments];
    NSArray *all = [self bagsWithPredicate:nil inContext:context];
    NSArray *expected = CDSQLNamesOf([all filteredArrayUsingPredicate:predicate]);

    XCTAssertEqualObjects(CDSQLNamesOf([self bagsWithPredicate:predicate inContext:context]), expected, @"%@", format);

    NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:@"Bag"];
    [fetch setPredicate:predicate];
    id store = [[[context persistentStoreCoordinator] persistentStores] firstObject];
    XCTAssertTrue([store respondsToSelector:@selector(_answersFetchRequestInDatabase:)]);
    XCTAssertEqual([store _answersFetchRequestInDatabase:fetch], translated, @"%@", format);
}

static NSDate *CDSQLDay(int day)
{
    return [NSDate dateWithTimeIntervalSinceReferenceDate:day * 86400.0 + 0.25];
}

static NSUUID *CDSQLUUID(NSString *string)
{
    return [[NSUUID alloc] initWithUUIDString:string];
}

/* Bags of every element type - empty, absent, one element, several - for
   the predicates below. */
- (void)fillBagsInContext:(NSManagedObjectContext *)context
{
    NSDecimalNumber *(^decimal)(NSString *) = ^(NSString *s) { return [NSDecimalNumber decimalNumberWithString:s]; };

    [self insertBagNamed:@"absent" values:@{} inContext:context];
    [self insertBagNamed:@"empty" values:@{ @"tags" : @[], @"counts" : @[], @"smalls" : @[], @"scores" : @[], @"ratios" : @[],
                                             @"amounts" : @[], @"flags" : @[], @"days" : @[], @"ids" : @[] } inContext:context];
    [self insertBagNamed:@"one" values:@{ @"tags" : @[ @"a" ], @"counts" : @[ @3 ], @"smalls" : @[ @(-2) ], @"scores" : @[ @0.1 ],
                                           @"ratios" : @[ @0.25f ], @"amounts" : @[ decimal(@"1.5") ], @"flags" : @[ @YES ],
                                           @"days" : @[ CDSQLDay(3) ], @"ids" : @[ CDSQLUUID(@"00000000-0000-0000-0000-00000000000A") ] }
               inContext:context];
    [self insertBagNamed:@"several" values:@{ @"tags" : @[ @"abc", @"B", @"it's \"quoted\"", @"zz" ],
                                               @"counts" : @[ @1, @9007199254740993LL, @(-7) ],
                                               @"smalls" : @[ @5, @300 ], @"scores" : @[ @0.75, @1e300, @(-2.5) ],
                                               @"ratios" : @[ @0.75f, @2.5f ], @"amounts" : @[ decimal(@"12345678901234567890.125"), decimal(@"-1") ],
                                               @"flags" : @[ @NO, @NO ], @"days" : @[ CDSQLDay(1), CDSQLDay(10) ],
                                               @"ids" : @[ CDSQLUUID(@"00000000-0000-0000-0000-00000000000B"), CDSQLUUID(@"F0000000-0000-0000-0000-000000000000") ] }
               inContext:context];
    [self insertBagNamed:@"mixed" values:@{ @"tags" : @[ @"a", @"ABD", @"é😀" ], @"counts" : @[ @3, @4 ], @"smalls" : @[ @0 ],
                                             @"scores" : @[ @0.5 ], @"ratios" : @[ @0.1f ], @"amounts" : @[ decimal(@"1.50") ],
                                             @"flags" : @[ @YES, @NO ], @"days" : @[ CDSQLDay(3), CDSQLDay(4) ],
                                             @"ids" : @[ CDSQLUUID(@"00000000-0000-0000-0000-00000000000A") ] }
               inContext:context];
}

/* Each element type comes back as it went in: the values, their order,
   and an absent array apart from an empty one. */
- (void)testArraysOfValuesRoundTrip
{
    if (![self databaseAvailable]) return;
    [self useArrayModel];

    NSDictionary *values = @{
        @"tags" : @[ @"plain", @"it's", @"\"quoted\"", @"back\\slash", @"line\nbreak\ttab", @"é😀", @"", [NSNull null] ],
        @"counts" : @[ @0, @(-1), @9223372036854775807LL, @(-9223372036854775807LL - 1), @9007199254740993LL ],
        @"smalls" : @[ @(-32768), @32767 ],
        @"scores" : @[ @0.1, @(1.0 / 3.0), @1e300, @(-5e-324), @(INFINITY), @(-INFINITY) ],
        @"ratios" : @[ @0.1f, @3.4e38f ],
        @"amounts" : @[ [NSDecimalNumber decimalNumberWithString:@"12345678901234567890.123456789"], [NSDecimalNumber decimalNumberWithString:@"-0.5"] ],
        @"flags" : @[ @YES, @NO, @YES ],
        @"days" : @[ [NSDate dateWithTimeIntervalSinceReferenceDate:123456789.123456], CDSQLDay(-400) ],
        @"ids" : @[ [NSUUID UUID], CDSQLUUID(@"00000000-0000-0000-0000-000000000000") ] };

    [self insertBagNamed:@"full" values:values inContext:self.context];
    [self insertBagNamed:@"empty" values:@{ @"tags" : @[], @"counts" : @[] } inContext:self.context];
    [self insertBagNamed:@"absent" values:@{} inContext:self.context];
    if (![self save]) return;

    NSManagedObjectContext *reopened = [self newContext];
    NSManagedObject *full = [[self bagsWithPredicate:[NSPredicate predicateWithFormat:@"name == 'full'"] inContext:reopened] firstObject];

    for (NSString *key in values)
        XCTAssertEqualObjects([full valueForKey:key], values[key], @"%@", key);

    NSManagedObject *empty = [[self bagsWithPredicate:[NSPredicate predicateWithFormat:@"name == 'empty'"] inContext:reopened] firstObject];
    XCTAssertEqualObjects([empty valueForKey:@"tags"], @[]);
    XCTAssertEqualObjects([empty valueForKey:@"counts"], @[]);
    XCTAssertNil([empty valueForKey:@"scores"]);

    NSManagedObject *absent = [[self bagsWithPredicate:[NSPredicate predicateWithFormat:@"name == 'absent'"] inContext:reopened] firstObject];
    XCTAssertNil([absent valueForKey:@"tags"]);

    /* A NaN, kept as text, comes back a NaN. */
    [full setValue:@[ @(NAN) ] forKey:@"scores"];
    if (![reopened save:NULL]) { XCTFail(@"could not save a NaN"); return; }
    NSManagedObjectContext *third = [self newContext];
    NSManagedObject *again = [[self bagsWithPredicate:[NSPredicate predicateWithFormat:@"name == 'full'"] inContext:third] firstObject];
    double nan = [[[again valueForKey:@"scores"] firstObject] doubleValue];
    XCTAssertTrue(nan != nan, @"%g", nan);
}

/* The forms a predicate asks inside an array with, for each element type:
   what the store answers is what memory does, and it answers them in the
   database. */
- (void)testPredicatesOverArraysAgreeWithMemory
{
    if (![self databaseAvailable]) return;
    [self useArrayModel];
    [self fillBagsInContext:self.context];
    if (![self save]) return;

    NSManagedObjectContext *context = [self newContext];
    NSArray *formats = @[
        @"ANY tags == 'a'", @"ANY tags != 'a'", @"ANY tags ==[c] 'b'", @"ANY tags !=[c] 'abd'",
        @"ANY tags BEGINSWITH 'ab'", @"ANY tags BEGINSWITH[c] 'ab'", @"ANY tags ENDSWITH 'c'", @"ANY tags CONTAINS 'quote'",
        @"ANY tags LIKE 'a*'", @"ANY tags < 'b'", @"ANY tags >= 'b'", @"ANY tags IN {'zz', 'B'}", @"ANY tags BETWEEN {'a', 'b'}",
        @"ALL tags != 'a'", @"ALL tags BEGINSWITH 'a'", @"NONE tags == 'a'", @"NOT (ANY tags == 'zz')",
        @"'a' IN tags", @"tags CONTAINS 'B'", @"tags CONTAINS 'b'",
        @"tags.@count == 0", @"tags.@count != 0", @"tags.@count > 1", @"tags.@count <= 1",
        @"SUBQUERY(tags, $t, $t BEGINSWITH 'a').@count > 0", @"SUBQUERY(tags, $t, $t == 'a' OR $t == 'zz').@count == 1",
        @"SUBQUERY(tags, $t, NOT ($t BEGINSWITH 'a')).@count >= 2",
        @"ANY counts > 3", @"ANY counts BETWEEN {2, 4}",
        @"ALL counts >= 0", @"ANY counts IN {-7, 4}", @"3 IN counts", @"counts.@count == 2",
        @"ANY smalls < 0", @"ANY smalls > 255", @"ANY scores > 0.5", @"ANY scores == 0.1", @"ANY scores < -1",
        @"ANY ratios < 0.5", @"ANY ratios == 0.25", @"ANY ratios == 0.1",
        @"ANY amounts > 1.5", @"ANY amounts == 1.5", @"ANY amounts > 1e19",
        @"ANY flags == YES", @"ALL flags == NO", @"ANY flags != YES",
        @"SUBQUERY(counts, $c, $c > 0 AND $c < 10).@count == 2" ];

    for (NSString *format in formats)
        [self assertBagPredicate:format arguments:nil translated:YES inContext:context];

    [self assertBagPredicate:@"%@ IN tags" arguments:@[ @"it's \"quoted\"" ] translated:YES inContext:context];
    /* A literal this large is a double to one framework's parser, so the
       numbers are given as such. */
    [self assertBagPredicate:@"ANY counts == %@" arguments:@[ @9007199254740993LL ] translated:YES inContext:context];
    [self assertBagPredicate:@"ANY counts == %@" arguments:@[ @9007199254740992LL ] translated:YES inContext:context];
    [self assertBagPredicate:@"ANY days > %@" arguments:@[ CDSQLDay(3) ] translated:YES inContext:context];
    [self assertBagPredicate:@"ANY days == %@" arguments:@[ CDSQLDay(3) ] translated:YES inContext:context];
    [self assertBagPredicate:@"ALL days < %@" arguments:@[ CDSQLDay(5) ] translated:YES inContext:context];
    [self assertBagPredicate:@"ANY ids == %@" arguments:@[ CDSQLUUID(@"00000000-0000-0000-0000-00000000000A") ] translated:YES inContext:context];
    [self assertBagPredicate:@"%@ IN ids" arguments:@[ CDSQLUUID(@"F0000000-0000-0000-0000-000000000000") ] translated:YES inContext:context];

    /* Mixed with the rest of a predicate, and counted. */
    [self assertBagPredicate:@"name BEGINSWITH 's' AND ANY counts < 0" arguments:nil translated:YES inContext:context];
    [self assertBagPredicate:@"ANY tags == 'a' OR ANY flags == NO" arguments:nil translated:YES inContext:context];

    /* A SUBQUERY over no array at all counts nil, as Foundation has it in
       memory: != 0 holds for it, == 0 and < 1 do not, == nil does. */
    XCTAssertEqualObjects(CDSQLNamesOf([self bagsWithPredicate:[NSPredicate predicateWithFormat:@"SUBQUERY(tags, $t, $t != 'a').@count != 0"] inContext:context]),
                          (@[ @"absent", @"mixed", @"several" ]));
    for (NSString *format in @[ @"SUBQUERY(tags, $t, $t != 'a').@count != 0", @"SUBQUERY(tags, $t, $t != 'a').@count == 0",
                                @"SUBQUERY(tags, $t, $t != 'a').@count < 1" ])
        [self assertBagPredicate:format arguments:nil translated:YES inContext:context];
    [self assertBagPredicate:@"SUBQUERY(tags, $t, $t != 'a').@count == nil" arguments:nil translated:NO inContext:context];

    NSFetchRequest *count = [NSFetchRequest fetchRequestWithEntityName:@"Bag"];
    [count setPredicate:[NSPredicate predicateWithFormat:@"ANY tags BEGINSWITH 'a'"]];
    XCTAssertEqual([context countForFetchRequest:count error:NULL], (NSUInteger)3);
}

/* An element with no value: != holds for it, == does not, and it counts. */
- (void)testNullElementsAgreeWithMemory
{
    if (![self databaseAvailable]) return;
    [self useArrayModel];
    [self insertBagNamed:@"aNull" values:@{ @"tags" : @[ @"a", [NSNull null] ], @"counts" : @[ [NSNull null] ] } inContext:self.context];
    [self insertBagNamed:@"null" values:@{ @"tags" : @[ [NSNull null] ] } inContext:self.context];
    [self insertBagNamed:@"a" values:@{ @"tags" : @[ @"a" ], @"counts" : @[ @1 ] } inContext:self.context];
    if (![self save]) return;

    NSManagedObjectContext *context = [self newContext];

    for (NSString *format in @[ @"ANY tags == 'a'", @"ANY tags != 'a'", @"ALL tags == 'a'", @"ALL tags != 'b'", @"NONE tags == 'a'",
                                @"'a' IN tags", @"tags.@count == 2", @"ANY counts != 1", @"ANY counts == 1",
                                @"SUBQUERY(tags, $t, $t != 'a').@count == 1" ])
        [self assertBagPredicate:format arguments:nil translated:YES inContext:context];
}

/* What the store cannot say exactly stays in memory, and says so:
   comparing an element with nil, which the frameworks answer differently;
   CONTAINS[c] over an array, which ignores [c] in memory. */
- (void)testUntranslatableArrayPredicatesStayInMemory
{
    if (![self databaseAvailable]) return;
    [self useArrayModel];
    [self fillBagsInContext:self.context];
    if (![self save]) return;

    NSManagedObjectContext *context = [self newContext];

    [self assertBagPredicate:@"tags CONTAINS[c] 'b'" arguments:nil translated:NO inContext:context];
    [self assertBagPredicate:@"tags == nil" arguments:nil translated:YES inContext:context];

    NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:@"Bag"];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"ANY tags == nil"]];
    id store = [[[context persistentStoreCoordinator] persistentStores] firstObject];
    XCTAssertFalse([store _answersFetchRequestInDatabase:fetch]);

    /* And a sort on an array is not one either. */
    [fetch setPredicate:nil];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]];
    XCTAssertTrue([store _answersFetchRequestInDatabase:fetch]);
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"tags" ascending:YES] ]];
    XCTAssertFalse([store _answersFetchRequestInDatabase:fetch]);
}

- (NSPersistentStoreCoordinator *)coordinatorForArrayModel:(NSManagedObjectModel *)model migrating:(BOOL)migrating error:(NSError **)error
{
    NSMutableDictionary *options = [self.storeOptions mutableCopy];
    if (migrating)
        options[[self migrateSchemaOptionKey]] = @YES;

    NSPersistentStoreCoordinator *coordinator = [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    if ([coordinator addPersistentStoreWithType:[self storeType] configuration:nil URL:self.storeURL options:options error:error] == nil)
        return nil;
    return coordinator;
}

- (NSDictionary *)bagValuesInCoordinator:(NSPersistentStoreCoordinator *)coordinator
{
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] init];
    [context setPersistentStoreCoordinator:coordinator];
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    for (NSManagedObject *bag in [self bagsWithPredicate:nil inContext:context])
        values[[bag valueForKey:@"name"]] = [bag dictionaryWithValuesForKeys:@[ @"tags", @"counts", @"days" ]];
    return values;
}

/* Marking an attribute an array of values, or taking the mark away, turns
   what its column holds from archives into JSON and back - when migrating
   is allowed, and refusing the store otherwise - and keeps the values. */
- (void)testMarkingArraysMigratesTheirValues
{
    if (![self databaseAvailable]) return;

    /* Archives first: the model without the marks. */
    self.context = nil;
    XCTAssertTrue([[self storeClass] destroyStoreAtURL:self.storeURL options:self.storeOptions error:NULL]);
    NSError *error = nil;
    NSPersistentStoreCoordinator *archives = [self coordinatorForArrayModel:CDSQLArrayModel(NO) migrating:NO error:&error];
    XCTAssertNotNil(archives, @"%@", error);
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] init];
    [context setPersistentStoreCoordinator:archives];
    [self insertBagNamed:@"one" values:@{ @"tags" : @[ @"a", @"b" ], @"counts" : @[ @1, @9007199254740993LL ], @"days" : @[ CDSQLDay(2) ] } inContext:context];
    [self insertBagNamed:@"empty" values:@{ @"tags" : @[] } inContext:context];
    [self insertBagNamed:@"absent" values:@{} inContext:context];
    XCTAssertTrue([context save:&error], @"%@", error);
    NSDictionary *before = [self bagValuesInCoordinator:archives];
    archives = nil;
    context = nil;

    /* Marked: refused without migrating, converted with it. */
    error = nil;
    XCTAssertNil([self coordinatorForArrayModel:CDSQLArrayModel(YES) migrating:NO error:&error]);
    XCTAssertEqual([error code], (NSInteger)NSPersistentStoreIncompatibleVersionHashError, @"%@", error);

    error = nil;
    NSPersistentStoreCoordinator *arrays = [self coordinatorForArrayModel:CDSQLArrayModel(YES) migrating:YES error:&error];
    XCTAssertNotNil(arrays, @"%@", error);
    XCTAssertEqualObjects([self bagValuesInCoordinator:arrays], before);

    context = [[NSManagedObjectContext alloc] init];
    [context setPersistentStoreCoordinator:arrays];
    [self assertBagPredicate:@"ANY counts == %@" arguments:@[ @9007199254740993LL ] translated:YES inContext:context];
    [self assertBagPredicate:@"'b' IN tags" arguments:nil translated:YES inContext:context];
    arrays = nil;
    context = nil;

    /* Opened again as it now is: nothing to do, so no option needed. */
    error = nil;
    XCTAssertNotNil([self coordinatorForArrayModel:CDSQLArrayModel(YES) migrating:NO error:&error], @"%@", error);

    /* And the marks taken away again: archives once more. */
    error = nil;
    XCTAssertNil([self coordinatorForArrayModel:CDSQLArrayModel(NO) migrating:NO error:&error]);
    error = nil;
    NSPersistentStoreCoordinator *back = [self coordinatorForArrayModel:CDSQLArrayModel(NO) migrating:YES error:&error];
    XCTAssertNotNil(back, @"%@", error);
    XCTAssertEqualObjects([self bagValuesInCoordinator:back], before);
}

/* -- composite attributes ---------------------------------------------- */

/* Composite attributes (NSCompositeAttributeDescription, macOS 14 and
   later, so made by name): Place(name, location{latitude, longitude,
   altitude}); Trip(name, start{latitude, longitude}, end{latitude,
   longitude, meta{label, when}}); Visit(name, place -> Place).  Each
   element is a column, named as Apple's SQLite store names it. */
static NSAttributeDescription *CDSQLElement(NSString *name, NSAttributeType type)
{
    NSAttributeDescription *attribute = [[NSAttributeDescription alloc] init];
    [attribute setName:name];
    [attribute setAttributeType:type];
    [attribute setOptional:YES];
    return attribute;
}

static NSAttributeDescription *CDSQLComposite(NSString *name, NSArray *elements)
{
    NSAttributeDescription *composite = [[NSClassFromString(@"NSCompositeAttributeDescription") alloc] init];
    [composite setName:name];
    [composite setOptional:YES];
    [(id)composite setValue:elements forKey:@"elements"];
    return composite;
}

static NSManagedObjectModel *CDSQLCompositeModel(BOOL withLocation)
{
    NSEntityDescription *place = [[NSEntityDescription alloc] init];
    [place setName:@"Place"];
    [place setManagedObjectClassName:@"NSManagedObject"];
    NSMutableArray *placeProperties = [NSMutableArray arrayWithObject:CDSQLElement(@"name", NSStringAttributeType)];
    if (withLocation)
        [placeProperties addObject:CDSQLComposite(@"location", @[ CDSQLElement(@"latitude", NSDoubleAttributeType),
                                                                  CDSQLElement(@"longitude", NSDoubleAttributeType),
                                                                  CDSQLElement(@"altitude", NSDoubleAttributeType) ])];

    NSEntityDescription *trip = [[NSEntityDescription alloc] init];
    [trip setName:@"Trip"];
    [trip setManagedObjectClassName:@"NSManagedObject"];
    [trip setProperties:@[ CDSQLElement(@"name", NSStringAttributeType),
                           CDSQLComposite(@"start", @[ CDSQLElement(@"latitude", NSDoubleAttributeType),
                                                       CDSQLElement(@"longitude", NSDoubleAttributeType) ]),
                           CDSQLComposite(@"end", @[ CDSQLElement(@"latitude", NSDoubleAttributeType),
                                                     CDSQLElement(@"longitude", NSDoubleAttributeType),
                                                     CDSQLComposite(@"meta", @[ CDSQLElement(@"label", NSStringAttributeType),
                                                                                CDSQLElement(@"when", NSDateAttributeType) ]) ]) ]];

    NSEntityDescription *visit = [[NSEntityDescription alloc] init];
    [visit setName:@"Visit"];
    [visit setManagedObjectClassName:@"NSManagedObject"];
    NSRelationshipDescription *visitPlace = [[NSRelationshipDescription alloc] init];
    NSRelationshipDescription *visits = [[NSRelationshipDescription alloc] init];
    [visitPlace setName:@"place"];
    [visitPlace setDestinationEntity:place];
    [visitPlace setMaxCount:1];
    [visitPlace setOptional:YES];
    [visitPlace setDeleteRule:NSNullifyDeleteRule];
    [visits setName:@"visits"];
    [visits setDestinationEntity:visit];
    [visits setMaxCount:0];
    [visits setOptional:YES];
    [visits setDeleteRule:NSNullifyDeleteRule];
    [visitPlace setInverseRelationship:visits];
    [visits setInverseRelationship:visitPlace];
    [visit setProperties:@[ CDSQLElement(@"name", NSStringAttributeType), visitPlace ]];
    [placeProperties addObject:visits];
    [place setProperties:placeProperties];

    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ place, trip, visit ]];
    return model;
}

static NSDictionary *CDSQLLocation(double latitude, double longitude)
{
    return @{ @"latitude" : @(latitude), @"longitude" : @(longitude) };
}

/* The store's schema made again for the composite model. */
- (void)useCompositeModel
{
    self.context = nil;
    NSError *error = nil;
    XCTAssertTrue([[self storeClass] destroyStoreAtURL:self.storeURL options:self.storeOptions error:&error], @"%@", error);
    self.model = CDSQLCompositeModel(YES);
    self.context = [self newContext];
}

- (NSManagedObject *)insertPlaceNamed:(NSString *)name location:(NSDictionary *)location inContext:(NSManagedObjectContext *)context
{
    NSManagedObject *place = [NSEntityDescription insertNewObjectForEntityForName:@"Place" inManagedObjectContext:context];
    [place setValue:name forKey:@"name"];
    [place setValue:location forKey:@"location"];
    NSManagedObject *visit = [NSEntityDescription insertNewObjectForEntityForName:@"Visit" inManagedObjectContext:context];
    [visit setValue:[@"visit of " stringByAppendingString:name] forKey:@"name"];
    [visit setValue:place forKey:@"place"];
    return place;
}

- (void)fillPlacesInContext:(NSManagedObjectContext *)context
{
    [self insertPlaceNamed:@"lausanne" location:@{ @"latitude" : @46.52, @"longitude" : @6.63, @"altitude" : @495 } inContext:context];
    [self insertPlaceNamed:@"geneva" location:CDSQLLocation(46.2, 6.14) inContext:context];
    [self insertPlaceNamed:@"zurich" location:CDSQLLocation(47.37, 8.54) inContext:context];
    [self insertPlaceNamed:@"nowhere" location:nil inContext:context];
    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"%@", error);
}

- (NSArray *)namesOf:(NSString *)entityName matching:(NSString *)format sortedBy:(NSArray *)sortDescriptors
               limit:(NSUInteger)limit inDatabase:(BOOL)inDatabase inContext:(NSManagedObjectContext *)context
{
    NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:entityName];
    if (format != nil)
        [fetch setPredicate:[NSPredicate predicateWithFormat:format]];
    [fetch setSortDescriptors:sortDescriptors];
    [fetch setFetchLimit:limit];

    NSError *error = nil;
    NSArray *found = [context executeFetchRequest:fetch error:&error];
    XCTAssertNotNil(found, @"%@: %@", format, error);

    id store = [[[context persistentStoreCoordinator] persistentStores] firstObject];
    XCTAssertEqual([store _answersFetchRequestInDatabase:fetch], inDatabase, @"%@ %@", format, sortDescriptors);

    if (sortDescriptors == nil) {
        /* What the predicate holds for in memory, among all the rows. */
        NSArray *all = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:entityName] error:NULL];
        XCTAssertEqualObjects(CDSQLNamesOf(found), CDSQLNamesOf([all filteredArrayUsingPredicate:[fetch predicate]]), @"%@", format);
        return CDSQLNamesOf(found);
    }
    return [found valueForKey:@"name"];
}

- (void)testCompositeAttributesRoundTrip
{
    if (![self databaseAvailable] || NSClassFromString(@"NSCompositeAttributeDescription") == Nil) return;
    [self useCompositeModel];
    NSDate *when = [NSDate dateWithTimeIntervalSinceReferenceDate:1000.5];

    [self insertPlaceNamed:@"full" location:@{ @"latitude" : @46.5, @"longitude" : @6.6, @"altitude" : @372 } inContext:self.context];
    [self insertPlaceNamed:@"partial" location:CDSQLLocation(1, 2) inContext:self.context];
    [self insertPlaceNamed:@"none" location:nil inContext:self.context];
    [self insertPlaceNamed:@"empty" location:@{} inContext:self.context];
    NSManagedObject *trip = [NSEntityDescription insertNewObjectForEntityForName:@"Trip" inManagedObjectContext:self.context];
    [trip setValue:@"trip" forKey:@"name"];
    [trip setValue:@{ @"latitude" : @1 } forKey:@"start"];
    [trip setValue:@{ @"latitude" : @2, @"meta" : @{ @"label" : @"x", @"when" : when } } forKey:@"end"];
    XCTAssertTrue([self save]);

    NSManagedObjectContext *reader = [self newContext];
    NSMutableDictionary *locations = [NSMutableDictionary dictionary];
    for (NSManagedObject *place in [reader executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Place"] error:NULL])
        locations[[place valueForKey:@"name"]] = [place valueForKey:@"location"] ?: [NSNull null];

    XCTAssertEqualObjects(locations[@"full"], (@{ @"latitude" : @46.5, @"longitude" : @6.6, @"altitude" : @372 }));
    XCTAssertEqualObjects(locations[@"partial"], CDSQLLocation(1, 2));
    XCTAssertEqualObjects(locations[@"none"], [NSNull null]);
    XCTAssertEqualObjects(locations[@"empty"], [NSNull null]);

    NSManagedObject *readTrip = [[reader executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Trip"] error:NULL] firstObject];
    XCTAssertEqualObjects([readTrip valueForKey:@"start"], @{ @"latitude" : @1 });
    XCTAssertEqualObjects([readTrip valueForKey:@"end"], (@{ @"latitude" : @2, @"meta" : @{ @"label" : @"x", @"when" : when } }));

    /* Changed whole, and taken away. */
    NSManagedObject *full = [[self fetchAllOf:@"Place" named:@"full" inContext:self.context] firstObject];
    [full setValue:@{ @"altitude" : @3 } forKey:@"location"];
    XCTAssertTrue([self save]);
    reader = [self newContext];
    XCTAssertEqualObjects([[[self fetchAllOf:@"Place" named:@"full" inContext:reader] firstObject] valueForKey:@"location"], @{ @"altitude" : @3 });
    [full setValue:nil forKey:@"location"];
    XCTAssertTrue([self save]);
    reader = [self newContext];
    XCTAssertNil([[[self fetchAllOf:@"Place" named:@"full" inContext:reader] firstObject] valueForKey:@"location"]);
}

- (NSArray *)fetchAllOf:(NSString *)entityName named:(NSString *)name inContext:(NSManagedObjectContext *)context
{
    NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:entityName];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"name == %@", name]];
    return [context executeFetchRequest:fetch error:NULL];
}

/* Each element a column, named as Apple's SQLite store names it; the
   composite none of its own. */
- (void)testEachCompositeElementHasAColumn
{
    if (![self databaseAvailable] || NSClassFromString(@"NSCompositeAttributeDescription") == Nil) return;
    [self useCompositeModel];
    [self fillPlacesInContext:self.context];

    id<CDSQLStoreCatalogue> store = (id)[[[self.context persistentStoreCoordinator] persistentStores] firstObject];
    NSError *error = nil;
    id<CDSQLCatalogueRows> rows = [store execute:@"SELECT \"ZLATITUDE\", \"ZLONGITUDE\", \"ZALTITUDE\" FROM \"ZPLACE\" WHERE \"ZNAME\" = $1"
                                      parameters:@[ @"lausanne" ] error:&error];
    XCTAssertNotNil(rows, @"%@", error);
    XCTAssertEqual([rows rowCount], (NSUInteger)1);
    XCTAssertEqualWithAccuracy([[rows stringAtRow:0 column:0] doubleValue], 46.52, 1e-12);
    XCTAssertEqualWithAccuracy([[rows stringAtRow:0 column:2] doubleValue], 495, 1e-12);
    XCTAssertNil([store execute:@"SELECT \"ZLOCATION\" FROM \"ZPLACE\"" parameters:nil error:NULL]);

    /* end before start: its elements take the plain names. */
    error = nil;
    XCTAssertNotNil([store execute:@"SELECT \"ZLATITUDE\", \"ZLONGITUDE\", \"ZLABEL\", \"ZWHEN\", \"ZLATITUDE1\", \"ZLONGITUDE1\" FROM \"ZTRIP\""
                        parameters:nil error:&error], @"%@", error);
}

/* A predicate over elements is asked in the database, through to-ones too,
   and agrees with memory; a composite compared whole is left to memory. */
- (void)testPredicatesOverCompositeElementsAreAskedInTheDatabase
{
    if (![self databaseAvailable] || NSClassFromString(@"NSCompositeAttributeDescription") == Nil) return;
    [self useCompositeModel];
    [self fillPlacesInContext:self.context];
    NSManagedObjectContext *reader = [self newContext];

    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude > 46.3" sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"lausanne", @"zurich" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude BETWEEN {46, 46.6} AND location.longitude < 7" sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"geneva", @"lausanne" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.altitude == nil" sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"geneva", @"nowhere", @"zurich" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.altitude != nil" sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"lausanne" ]));
    XCTAssertEqualObjects([self namesOf:@"Visit" matching:@"place.location.longitude > 6.5" sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"visit of lausanne", @"visit of zurich" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location == nil" sortedBy:nil limit:0 inDatabase:NO inContext:reader],
                          (@[ @"nowhere" ]));

    NSManagedObject *trip = [NSEntityDescription insertNewObjectForEntityForName:@"Trip" inManagedObjectContext:self.context];
    [trip setValue:@"t" forKey:@"name"];
    [trip setValue:@{ @"meta" : @{ @"label" : @"x" } } forKey:@"end"];
    XCTAssertTrue([self save]);
    reader = [self newContext];
    XCTAssertEqualObjects([self namesOf:@"Trip" matching:@"end.meta.label == 'x'" sortedBy:nil limit:0 inDatabase:YES inContext:reader], (@[ @"t" ]));
}

- (void)testFetchesSortByACompositeElement
{
    if (![self databaseAvailable] || NSClassFromString(@"NSCompositeAttributeDescription") == Nil) return;
    [self useCompositeModel];
    [self fillPlacesInContext:self.context];
    NSManagedObjectContext *reader = [self newContext];

    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude != nil"
                               sortedBy:@[ [NSSortDescriptor sortDescriptorWithKey:@"location.latitude" ascending:NO] ]
                                  limit:2 inDatabase:YES inContext:reader],
                          (@[ @"zurich", @"lausanne" ]));
    XCTAssertEqualObjects([self namesOf:@"Visit" matching:@"place.location.latitude != nil"
                               sortedBy:@[ [NSSortDescriptor sortDescriptorWithKey:@"place.location.longitude" ascending:YES] ]
                                  limit:0 inDatabase:YES inContext:reader],
                          (@[ @"visit of geneva", @"visit of lausanne", @"visit of zurich" ]));
}

/* A composite added to a model the store was made for is columns added
   to its table. */
- (void)testAddingACompositeAddsItsColumns
{
    if (![self databaseAvailable] || NSClassFromString(@"NSCompositeAttributeDescription") == Nil) return;
    self.context = nil;
    NSError *error = nil;
    XCTAssertTrue([[self storeClass] destroyStoreAtURL:self.storeURL options:self.storeOptions error:&error], @"%@", error);

    NSManagedObjectContext *before = [[NSManagedObjectContext alloc] init];
    [before setPersistentStoreCoordinator:[self coordinatorForArrayModel:CDSQLCompositeModel(NO) migrating:NO error:&error]];
    XCTAssertNotNil([before persistentStoreCoordinator], @"%@", error);
    NSManagedObject *place = [NSEntityDescription insertNewObjectForEntityForName:@"Place" inManagedObjectContext:before];
    [place setValue:@"old" forKey:@"name"];
    XCTAssertTrue([before save:&error], @"%@", error);
    before = nil;

    NSPersistentStoreCoordinator *after = [self coordinatorForArrayModel:CDSQLCompositeModel(YES) migrating:YES error:&error];
    XCTAssertNotNil(after, @"%@", error);
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] init];
    [context setPersistentStoreCoordinator:after];
    NSManagedObject *old = [[self fetchAllOf:@"Place" named:@"old" inContext:context] firstObject];
    XCTAssertNil([old valueForKey:@"location"]);
    [old setValue:CDSQLLocation(1, 2) forKey:@"location"];
    XCTAssertTrue([context save:&error], @"%@", error);

    NSManagedObjectContext *reader = [[NSManagedObjectContext alloc] init];
    [reader setPersistentStoreCoordinator:after];
    XCTAssertEqualObjects([[[self fetchAllOf:@"Place" named:@"old" inContext:reader] firstObject] valueForKey:@"location"], CDSQLLocation(1, 2));
}

/* -- distances (CDDistance.h) ------------------------------------------ */

- (void)fillFarPlacesInContext:(NSManagedObjectContext *)context
{
    [self insertPlaceNamed:@"east" location:CDSQLLocation(0, 179.9) inContext:context];
    [self insertPlaceNamed:@"west" location:CDSQLLocation(0, -179.9) inContext:context];
    [self insertPlaceNamed:@"pole-a" location:CDSQLLocation(89.9, 0) inContext:context];
    [self insertPlaceNamed:@"pole-b" location:CDSQLLocation(89.9, 180) inContext:context];
    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"%@", error);
}

/* A comparison of a distance is asked in the database - the formula, and
   the bounding box of the circle - and agrees with memory, across the
   180th meridian and at the pole too, where the box has no longitudes. */
- (void)testDistancePredicatesAreAskedInTheDatabase
{
    if (![self databaseAvailable] || NSClassFromString(@"NSCompositeAttributeDescription") == Nil) return;
    [self useCompositeModel];
    [self fillPlacesInContext:self.context];
    [self fillFarPlacesInContext:self.context];
    NSManagedObjectContext *reader = [self newContext];
    NSString *from = @"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 46.52, 6.63)";
    NSString *(^with)(NSString *) = ^(NSString *rest) { return [from stringByAppendingString:rest]; };

    XCTAssertEqualObjects([self namesOf:@"Place" matching:with(@" < 100000") sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"geneva", @"lausanne" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:with(@" BETWEEN {100000, 200000}") sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"zurich" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:[@"100000 >= " stringByAppendingString:from] sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"geneva", @"lausanne" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:with(@" == nil") sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"nowhere" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:with(@" != 51768") sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"east", @"geneva", @"lausanne", @"nowhere", @"pole-a", @"pole-b", @"west", @"zurich" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 0, 179.9) < 50000"
                               sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"east", @"west" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 89.9, 0) < 50000"
                               sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"pole-a", @"pole-b" ]));
}

/* The nearest first, so many of them: a dictionary request that fetches
   the distance and sorts by it, in one statement. */
- (void)testTheNearestComeFirstInOneStatement
{
    if (![self databaseAvailable] || NSClassFromString(@"NSCompositeAttributeDescription") == Nil) return;
    [self useCompositeModel];
    [self fillPlacesInContext:self.context];
    [self fillFarPlacesInContext:self.context];

    NSExpressionDescription *distance = [[NSExpressionDescription alloc] init];
    [distance setName:@"distance"];
    [distance setExpression:CDDistanceExpression(@"location", 46.52, 6.63)];
    [distance setExpressionResultType:NSDoubleAttributeType];

    NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:@"Place"];
    [fetch setResultType:NSDictionaryResultType];
    [fetch setPropertiesToFetch:@[ @"name", distance ]];
    [fetch setPredicate:[NSPredicate predicateWithFormat:@"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 46.52, 6.63) < 5000000"]];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"distance" ascending:YES] ]];
    [fetch setFetchLimit:2];

    NSManagedObjectContext *reader = [self newContext];
    id store = [[[reader persistentStoreCoordinator] persistentStores] firstObject];
    XCTAssertTrue([store _answersFetchRequestInDatabase:fetch]);

    NSError *error = nil;
    NSArray *rows = [reader executeFetchRequest:fetch error:&error];
    XCTAssertEqualObjects([rows valueForKey:@"name"], (@[ @"lausanne", @"geneva" ]), @"%@", error);
    XCTAssertEqualWithAccuracy([[[rows lastObject] objectForKey:@"distance"] doubleValue], 51768.60918093736, 1e-3);

    [fetch setPredicate:nil];
    [fetch setSortDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"distance" ascending:NO] ]];
    [fetch setFetchLimit:1];
    rows = [reader executeFetchRequest:fetch error:&error];
    XCTAssertEqual([rows count], (NSUInteger)1, @"%@", error);
    NSArray *farthest = @[ @"east", @"west" ];
    XCTAssertTrue([farthest containsObject:[[rows firstObject] objectForKey:@"name"]], @"%@", rows);
}

/* -- R-tree fetch indexes ------------------------------------------------ */

/* Spot(name, lat, lon, rank), lat and lon Floats in an R-tree index, as
   Apple's Core Data allows one, and rank an R-tree of one. */
- (void)useSpotModel
{
    NSEntityDescription *spot = [[NSEntityDescription alloc] init];
    [spot setName:@"Spot"];
    [spot setManagedObjectClassName:@"NSManagedObject"];
    NSAttributeDescription *lat = CDSQLElement(@"lat", NSFloatAttributeType);
    NSAttributeDescription *lon = CDSQLElement(@"lon", NSFloatAttributeType);
    NSAttributeDescription *rank = CDSQLElement(@"rank", NSInteger32AttributeType);
    [spot setProperties:@[ CDSQLElement(@"name", NSStringAttributeType), lat, lon, rank ]];
    [spot setIndexes:@[
        [[NSFetchIndexDescription alloc] initWithName:@"byPoint" elements:@[
            [[NSFetchIndexElementDescription alloc] initWithProperty:lat collationType:NSFetchIndexElementTypeRTree],
            [[NSFetchIndexElementDescription alloc] initWithProperty:lon collationType:NSFetchIndexElementTypeRTree] ]],
        [[NSFetchIndexDescription alloc] initWithName:@"byRank" elements:@[
            [[NSFetchIndexElementDescription alloc] initWithProperty:rank collationType:NSFetchIndexElementTypeRTree] ]] ]];

    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ spot ]];

    self.context = nil;
    NSError *error = nil;
    XCTAssertTrue([[self storeClass] destroyStoreAtURL:self.storeURL options:self.storeOptions error:&error], @"%@", error);
    self.model = model;
    self.context = [self newContext];
}

- (NSSet *)indexNamesOfStore:(id<CDSQLStoreCatalogue>)store
{
    NSError *error = nil;
    id<CDSQLCatalogueRows> rows = [store execute:[store indexesInSchemaSQL] parameters:nil error:&error];
    NSMutableSet *names = [NSMutableSet set];

    XCTAssertNotNil(rows, @"%@", error);
    for (NSUInteger row = 0; row < [rows rowCount]; row++)
        [names addObject:[[rows stringAtRow:row column:0] lowercaseString]];
    return names;
}

/* An R-tree index of a point is the database's spatial index of it where
   it has one (PostgreSQL's GiST), a B-tree of the columns where not, and
   one of one column a B-tree of it.  A fetch that bounds both the point's
   columns asks within the box the index serves; one that leaves one
   unbounded, which a row without that value may match, does not. */
- (void)testAnRTreeOfAPointIsTheDatabasesSpatialIndex
{
    if (![self databaseAvailable]) return;
    [self useSpotModel];
    id<CDSQLStoreCatalogue> store = (id)[[[self.context persistentStoreCoordinator] persistentStores] firstObject];
    NSSet *names = [self indexNamesOfStore:store];
    BOOL spatial = [(id)store respondsToSelector:@selector(spatialIndexOfColumns:)];

    XCTAssertTrue([names containsObject:@"z_spot_bypoint"], @"%@", names);
    XCTAssertTrue([names containsObject:@"z_spot_byrank"], @"%@", names);
    if (spatial) {
        NSError *error = nil;
        id<CDSQLCatalogueRows> definition = [store execute:@"SELECT indexdef FROM pg_indexes WHERE indexname = 'Z_Spot_byPoint'"
                                                parameters:nil error:&error];
        NSString *sql = [definition rowCount] > 0 ? [definition stringAtRow:0 column:0] : nil;
        XCTAssertTrue([sql containsString:@"gist"] && [sql containsString:@"point("], @"%@", sql);
    }

    NSDictionary *spots = @{ @"lausanne" : @[ @46.52, @6.63 ], @"geneva" : @[ @46.2, @6.14 ], @"zurich" : @[ @47.37, @8.54 ],
                             @"west" : @[ @0, @-179.9 ], @"half" : @[ @46.25 ], @"nowhere" : @[] };
    for (NSString *name in spots) {
        NSManagedObject *spot = [NSEntityDescription insertNewObjectForEntityForName:@"Spot" inManagedObjectContext:self.context];
        NSArray *point = [spots objectForKey:name];
        [spot setValue:name forKey:@"name"];
        [spot setValue:([point count] > 0 ? [point objectAtIndex:0] : nil) forKey:@"lat"];
        [spot setValue:([point count] > 1 ? [point objectAtIndex:1] : nil) forKey:@"lon"];
        [spot setValue:@([name length]) forKey:@"rank"];
    }
    XCTAssertTrue([self save]);
    NSManagedObjectContext *reader = [self newContext];
    NSEntityDescription *entity = [[self.model entitiesByName] objectForKey:@"Spot"];
    NSString *(^condition)(NSString *) = ^(NSString *format) {
        return [(id)store _spatialConditionForPredicate:[NSPredicate predicateWithFormat:format] entity:entity];
    };

    XCTAssertEqualObjects([self namesOf:@"Spot" matching:@"lat BETWEEN {46, 46.6} AND lon > 0" sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"geneva", @"lausanne" ]));
    XCTAssertEqualObjects([self namesOf:@"Spot" matching:@"lat BETWEEN {46, 46.6}" sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"geneva", @"half", @"lausanne" ]));
    XCTAssertEqualObjects([self namesOf:@"Spot" matching:@"46.3 >= lat AND lon < 100" sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"geneva", @"west" ]));
    XCTAssertEqualObjects([self namesOf:@"Spot" matching:@"(lat < 46.3 AND lon > 0) OR name == 'x'" sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"geneva" ]));
    XCTAssertEqualObjects([self namesOf:@"Spot" matching:@"rank >= 6 AND lat > 40 AND lon > 7" sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"zurich" ]));

    if (spatial) {
        XCTAssertTrue([condition(@"lat BETWEEN {46, 46.6} AND lon > 0") containsString:@"<@ box("], @"%@", condition(@"lat BETWEEN {46, 46.6} AND lon > 0"));
        XCTAssertTrue([condition(@"46.3 >= lat AND lon < 100 AND name != 'x'") containsString:@"<@ box("]);
    }
    XCTAssertNil(condition(@"lat BETWEEN {46, 46.6}"), @"longitudes unbounded");
    XCTAssertNil(condition(@"(lat < 46.3 AND lon > 0) OR name == 'x'"), @"an OR bounds nothing");
    XCTAssertNil(condition(@"rank > 6"), @"no point's");
}

#if GNUSTEP
/* FreeCoreData's own: a composite's elements in an R-tree index, by their
   key paths, and the box of a distance found in it. */
- (void)testAnRTreeOfACompositesElementsServesDistances
{
    if (![self databaseAvailable]) return;
    NSManagedObjectModel *model = CDSQLCompositeModel(YES);
    NSEntityDescription *place = [[model entitiesByName] objectForKey:@"Place"];
    NSCompositeAttributeDescription *location = [[place attributesByName] objectForKey:@"location"];
    [place setIndexes:@[
        [[NSFetchIndexDescription alloc] initWithName:@"byPoint" elements:@[
            [NSFetchIndexElementDescription cd_indexElementWithKeyPath:@"location.latitude" ofComposite:location collationType:NSFetchIndexElementTypeRTree],
            [NSFetchIndexElementDescription cd_indexElementWithKeyPath:@"location.longitude" ofComposite:location collationType:NSFetchIndexElementTypeRTree] ]],
        [[NSFetchIndexDescription alloc] initWithName:@"byAltitude" elements:@[
            [NSFetchIndexElementDescription cd_indexElementWithKeyPath:@"location.altitude" ofComposite:location collationType:NSFetchIndexElementTypeBinary] ]] ]];
    self.context = nil;
    NSError *error = nil;
    XCTAssertTrue([[self storeClass] destroyStoreAtURL:self.storeURL options:self.storeOptions error:&error], @"%@", error);
    self.model = model;
    self.context = [self newContext];
    [self fillPlacesInContext:self.context];
    [self fillFarPlacesInContext:self.context];

    id<CDSQLStoreCatalogue> store = (id)[[[self.context persistentStoreCoordinator] persistentStores] firstObject];
    NSSet *names = [self indexNamesOfStore:store];
    XCTAssertTrue([names containsObject:@"z_place_bypoint"], @"%@", names);
    XCTAssertTrue([names containsObject:@"z_place_byaltitude"], @"%@", names);

    NSManagedObjectContext *reader = [self newContext];
    NSString *from = @"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 46.52, 6.63)";

    XCTAssertEqualObjects([self namesOf:@"Place" matching:[from stringByAppendingString:@" < 100000"] sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"geneva", @"lausanne" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 0, 179.9) < 50000"
                               sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"east", @"west" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 89.9, 0) < 50000"
                               sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"pole-a", @"pole-b" ]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.altitude > 100" sortedBy:nil limit:0 inDatabase:YES inContext:reader],
                          (@[ @"lausanne" ]));

    if ([(id)store respondsToSelector:@selector(spatialIndexOfColumns:)]) {
        NSString *box = [(id)store _spatialConditionForPredicate:[NSPredicate predicateWithFormat:[from stringByAppendingString:@" < 100000"]] entity:place];
        XCTAssertTrue([box containsString:@"<@ box("], @"%@", box);
        XCTAssertNil([(id)store _spatialConditionForPredicate:[NSPredicate predicateWithFormat:@"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 89.9, 0) < 50000"]
                                                       entity:place], @"no longitudes near the pole");
    }
}
#endif
