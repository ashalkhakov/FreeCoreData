/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
/* NSCompositeAttributeTests - composite attributes
   (NSCompositeAttributeDescription, Apple: macOS 14/iOS 17), against
   Apple's Core Data on macOS and the port on GNUstep.

   Seen on macOS (2026-12): the value is a dictionary of the elements'
   values, nil for a new object and for one whose elements are all NULL
   (an empty dictionary saves as nil); a value missing an element reads
   back without its key; a composite within a composite is a dictionary
   within it.  The SQLite store keeps each element in a column named after
   the element alone, ZLATITUDE, the first free of ZLATITUDE1, ... where
   two share a name, and asks for "location.latitude" in SQL, nested key
   paths too, and sorts by it.  Apple's atomic stores refuse a model with a
   composite attribute, so the XML and in-memory tests are GNUstep's. */

#import <XCTest/XCTest.h>
#import <CoreData/CoreData.h>
#import <sqlite3.h>
#if GNUSTEP
#import <CoreData/CDDistance.h>

@interface NSObject (CDAnswersInDatabase)
- (BOOL)_answersFetchRequestInDatabase:(NSFetchRequest *)request;
@end
#else
#import "../CoreData/CDDistance.h"
#endif

static NSAttributeDescription *attribute(NSString *name, NSAttributeType type)
{
    NSAttributeDescription *attribute = [[NSAttributeDescription alloc] init];
    [attribute setName:name];
    [attribute setAttributeType:type];
    [attribute setOptional:YES];
    return attribute;
}

static NSCompositeAttributeDescription *composite(NSString *name, NSArray *elements)
{
    NSCompositeAttributeDescription *composite = [[NSCompositeAttributeDescription alloc] init];
    [composite setName:name];
    [composite setOptional:YES];
    [composite setElements:elements];
    return composite;
}

static NSCompositeAttributeDescription *locationAttribute(NSString *name)
{
    return composite(name, [NSArray arrayWithObjects:
        attribute(@"latitude", NSDoubleAttributeType),
        attribute(@"longitude", NSDoubleAttributeType),
        attribute(@"altitude", NSDoubleAttributeType), nil]);
}

/* Place(name, location{latitude, longitude, altitude});
   Trip(name, start{latitude, longitude},
        end{latitude, longitude, meta{label, when}}). */
static NSManagedObjectModel *compositeModel(void)
{
    NSEntityDescription *place = [[NSEntityDescription alloc] init];
    [place setName:@"Place"];
    [place setManagedObjectClassName:@"NSManagedObject"];
    [place setProperties:[NSArray arrayWithObjects:
        attribute(@"name", NSStringAttributeType), locationAttribute(@"location"), nil]];

    NSEntityDescription *trip = [[NSEntityDescription alloc] init];
    [trip setName:@"Trip"];
    [trip setManagedObjectClassName:@"NSManagedObject"];
    [trip setProperties:[NSArray arrayWithObjects:
        attribute(@"name", NSStringAttributeType),
        composite(@"start", [NSArray arrayWithObjects:
            attribute(@"latitude", NSDoubleAttributeType),
            attribute(@"longitude", NSDoubleAttributeType), nil]),
        composite(@"end", [NSArray arrayWithObjects:
            attribute(@"latitude", NSDoubleAttributeType),
            attribute(@"longitude", NSDoubleAttributeType),
            composite(@"meta", [NSArray arrayWithObjects:
                attribute(@"label", NSStringAttributeType),
                attribute(@"when", NSDateAttributeType), nil]), nil]), nil]];

    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:[NSArray arrayWithObjects:place, trip, nil]];
    return model;
}

static NSDictionary *location(double latitude, double longitude)
{
    return [NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithDouble:latitude], @"latitude",
        [NSNumber numberWithDouble:longitude], @"longitude", nil];
}

@interface NSCompositeAttributeTests : XCTestCase
@property (nonatomic, strong) NSURL *storeURL;
@property (nonatomic, strong) NSManagedObjectModel *model;
@end

@implementation NSCompositeAttributeTests

- (void)setUp
{
    NSString *name = [NSString stringWithFormat:@"composite-%@.sqlite", [[NSUUID UUID] UUIDString]];
    self.storeURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    self.model = compositeModel();
}

- (void)tearDown
{
    NSFileManager *manager = [NSFileManager defaultManager];
    for (NSString *suffix in [NSArray arrayWithObjects:@"", @"-wal", @"-shm", nil])
        [manager removeItemAtPath:[[self.storeURL path] stringByAppendingString:suffix] error:NULL];
}

- (NSManagedObjectContext *)contextWithStoreType:(NSString *)type URL:(NSURL *)url
{
    NSPersistentStoreCoordinator *coordinator =
        [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:self.model];
    NSError *error = nil;
    XCTAssertNotNil([coordinator addPersistentStoreWithType:type configuration:nil URL:url options:nil error:&error], @"%@", error);
    NSManagedObjectContext *context =
        [[NSManagedObjectContext alloc] initWithConcurrencyType:NSMainQueueConcurrencyType];
    [context setPersistentStoreCoordinator:coordinator];
    return context;
}

- (NSManagedObjectContext *)context
{
    return [self contextWithStoreType:NSSQLiteStoreType URL:self.storeURL];
}

- (NSManagedObject *)insertPlace:(NSString *)name location:(NSDictionary *)value into:(NSManagedObjectContext *)context
{
    NSManagedObject *place = [NSEntityDescription insertNewObjectForEntityForName:@"Place" inManagedObjectContext:context];
    [place setValue:name forKey:@"name"];
    [place setValue:value forKey:@"location"];
    return place;
}

- (NSArray *)namesOf:(NSString *)entity matching:(NSString *)format arguments:(NSArray *)arguments
              sortedBy:(NSString *)key ascending:(BOOL)ascending in:(NSManagedObjectContext *)context
{
    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:entity];
    if (format != nil)
        [request setPredicate:[NSPredicate predicateWithFormat:format argumentArray:arguments]];
    [request setSortDescriptors:[NSArray arrayWithObjects:
        [NSSortDescriptor sortDescriptorWithKey:(key != nil) ? key : @"name" ascending:ascending],
        [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES], nil]];
    NSError *error = nil;
    NSArray *found = [context executeFetchRequest:request error:&error];
    XCTAssertNotNil(found, @"%@: %@", format, error);
    return [found valueForKey:@"name"];
}

- (NSArray *)namesOf:(NSString *)entity matching:(NSString *)format in:(NSManagedObjectContext *)context
{
    return [self namesOf:entity matching:format arguments:nil sortedBy:nil ascending:YES in:context];
}

/* The columns of a table of the store, by name: their declared types. */
- (NSDictionary *)columnsOfTable:(NSString *)table
{
    NSMutableDictionary *columns = [NSMutableDictionary dictionary];
    sqlite3 *database = NULL;
    sqlite3_stmt *statement = NULL;
    NSString *sql = [NSString stringWithFormat:@"PRAGMA table_info(%@)", table];

    sqlite3_open([[self.storeURL path] UTF8String], &database);
    sqlite3_prepare_v2(database, [sql UTF8String], -1, &statement, NULL);
    while (sqlite3_step(statement) == SQLITE_ROW)
        [columns setObject:[NSString stringWithUTF8String:(const char *)sqlite3_column_text(statement, 2)]
                    forKey:[NSString stringWithUTF8String:(const char *)sqlite3_column_text(statement, 1)]];
    sqlite3_finalize(statement);
    sqlite3_close(database);
    return columns;
}

#pragma mark - The description

- (void)testACompositeIsAnAttributeOfItsOwnType
{
    NSEntityDescription *place = [[self.model entitiesByName] objectForKey:@"Place"];
    NSCompositeAttributeDescription *location = [[place attributesByName] objectForKey:@"location"];

    XCTAssertTrue([location isKindOfClass:[NSCompositeAttributeDescription class]]);
    XCTAssertEqual([location attributeType], (NSAttributeType)NSCompositeAttributeType);
    XCTAssertEqual((NSUInteger)NSCompositeAttributeType, (NSUInteger)2100);
    XCTAssertEqualObjects([location attributeValueClassName], @"NSDictionary");
    XCTAssertEqualObjects([[location elements] valueForKey:@"name"],
                          ([NSArray arrayWithObjects:@"latitude", @"longitude", @"altitude", nil]));
    XCTAssertEqual([[[NSCompositeAttributeDescription alloc] init] attributeType], (NSAttributeType)NSCompositeAttributeType);
}

- (void)testTheElementsArePartOfTheVersionHash
{
    NSCompositeAttributeDescription *doubles = locationAttribute(@"location");
    NSCompositeAttributeDescription *same = locationAttribute(@"location");
    NSCompositeAttributeDescription *floats = composite(@"location", [NSArray arrayWithObjects:
        attribute(@"latitude", NSFloatAttributeType),
        attribute(@"longitude", NSDoubleAttributeType),
        attribute(@"altitude", NSDoubleAttributeType), nil]);

    XCTAssertEqualObjects([doubles versionHash], [same versionHash]);
    XCTAssertNotEqualObjects([doubles versionHash], [floats versionHash]);
}

- (void)testACompositeArchivesWithItsElements
{
    NSManagedObjectModel *copy = [NSKeyedUnarchiver unarchiveObjectWithData:
        [NSKeyedArchiver archivedDataWithRootObject:self.model]];
    NSEntityDescription *trip = [[copy entitiesByName] objectForKey:@"Trip"];
    NSCompositeAttributeDescription *end = [[trip attributesByName] objectForKey:@"end"];

    XCTAssertTrue([end isKindOfClass:[NSCompositeAttributeDescription class]]);
    XCTAssertEqual([end attributeType], (NSAttributeType)NSCompositeAttributeType);
    XCTAssertEqualObjects([[end elements] valueForKey:@"name"],
                          ([NSArray arrayWithObjects:@"latitude", @"longitude", @"meta", nil]));
    XCTAssertTrue([[[end elements] lastObject] isKindOfClass:[NSCompositeAttributeDescription class]]);
    XCTAssertEqualObjects([[[[end elements] lastObject] elements] valueForKey:@"name"],
                          ([NSArray arrayWithObjects:@"label", @"when", nil]));
    XCTAssertEqualObjects([copy entityVersionHashesByName], [self.model entityVersionHashesByName]);
}

#pragma mark - Values

- (void)testTheValueIsADictionaryAndNilForANewObject
{
    NSManagedObjectContext *context = [self context];
    NSManagedObject *place = [NSEntityDescription insertNewObjectForEntityForName:@"Place" inManagedObjectContext:context];

    XCTAssertNil([place valueForKey:@"location"]);
    [place setValue:location(46.5, 6.6) forKey:@"location"];
    XCTAssertEqualObjects([place valueForKeyPath:@"location.latitude"], [NSNumber numberWithDouble:46.5]);
    XCTAssertEqualObjects([[place changedValues] objectForKey:@"location"], location(46.5, 6.6));
}

- (void)testValuesRoundTripThroughTheSQLiteStore
{
    NSManagedObjectContext *context = [self context];
    NSDate *when = [NSDate dateWithTimeIntervalSinceReferenceDate:1000];

    [self insertPlace:@"full" location:[NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithDouble:46.5], @"latitude", [NSNumber numberWithDouble:6.6], @"longitude",
        [NSNumber numberWithDouble:372], @"altitude", nil] into:context];
    [self insertPlace:@"partial" location:location(1, 2) into:context];
    [self insertPlace:@"none" location:nil into:context];
    [self insertPlace:@"empty" location:[NSDictionary dictionary] into:context];

    NSManagedObject *trip = [NSEntityDescription insertNewObjectForEntityForName:@"Trip" inManagedObjectContext:context];
    [trip setValue:@"trip" forKey:@"name"];
    [trip setValue:[NSDictionary dictionaryWithObject:[NSNumber numberWithDouble:1] forKey:@"latitude"] forKey:@"start"];
    [trip setValue:[NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithDouble:2], @"latitude",
        [NSDictionary dictionaryWithObjectsAndKeys:@"x", @"label", when, @"when", nil], @"meta", nil] forKey:@"end"];

    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"%@", error);

    NSManagedObjectContext *reader = [self context];
    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:@"Place"];
    NSMutableDictionary *byName = [NSMutableDictionary dictionary];
    for (NSManagedObject *place in [reader executeFetchRequest:request error:NULL])
        [byName setObject:([place valueForKey:@"location"] != nil) ? [place valueForKey:@"location"] : [NSNull null]
                   forKey:[place valueForKey:@"name"]];

    XCTAssertEqualObjects([byName objectForKey:@"full"], ([NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithDouble:46.5], @"latitude", [NSNumber numberWithDouble:6.6], @"longitude",
        [NSNumber numberWithDouble:372], @"altitude", nil]));
    XCTAssertEqualObjects([byName objectForKey:@"partial"], location(1, 2), @"a missing element is a missing key");
    XCTAssertEqualObjects([byName objectForKey:@"none"], [NSNull null]);
    XCTAssertEqualObjects([byName objectForKey:@"empty"], [NSNull null], @"no element, no dictionary");

    NSManagedObject *readTrip = [[reader executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Trip"] error:NULL] lastObject];
    XCTAssertEqualObjects([readTrip valueForKey:@"start"], [NSDictionary dictionaryWithObject:[NSNumber numberWithDouble:1] forKey:@"latitude"]);
    XCTAssertEqualObjects([readTrip valueForKeyPath:@"end.meta.label"], @"x");
    XCTAssertEqualObjects([readTrip valueForKeyPath:@"end.meta.when"], when);
    XCTAssertEqualObjects([readTrip valueForKeyPath:@"end.latitude"], [NSNumber numberWithDouble:2]);
}

- (void)testAChangedValueIsSavedWhole
{
    NSManagedObjectContext *context = [self context];
    NSManagedObject *place = [self insertPlace:@"p" location:location(1, 2) into:context];
    XCTAssertTrue([context save:NULL]);

    [place setValue:[NSDictionary dictionaryWithObject:[NSNumber numberWithDouble:3] forKey:@"altitude"] forKey:@"location"];
    XCTAssertTrue([context save:NULL]);

    NSManagedObjectContext *reader = [self context];
    NSManagedObject *read = [[reader executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Place"] error:NULL] lastObject];
    XCTAssertEqualObjects([read valueForKey:@"location"], [NSDictionary dictionaryWithObject:[NSNumber numberWithDouble:3] forKey:@"altitude"]);

    [place setValue:nil forKey:@"location"];
    XCTAssertTrue([context save:NULL]);
    reader = [self context];
    read = [[reader executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Place"] error:NULL] lastObject];
    XCTAssertNil([read valueForKey:@"location"]);
}

#pragma mark - The SQLite store's columns

- (void)testEachElementHasAColumnNamedAsApplesAre
{
    NSManagedObjectContext *context = [self context];
    [self insertPlace:@"p" location:location(1, 2) into:context];
    XCTAssertTrue([context save:NULL]);

    NSDictionary *place = [self columnsOfTable:@"ZPLACE"];
    XCTAssertEqualObjects([place objectForKey:@"ZLATITUDE"], @"FLOAT");
    XCTAssertEqualObjects([place objectForKey:@"ZLONGITUDE"], @"FLOAT");
    XCTAssertEqualObjects([place objectForKey:@"ZALTITUDE"], @"FLOAT");
    XCTAssertNil([place objectForKey:@"ZLOCATION"], @"the composite has no column of its own");

    /* end before start: its elements take the plain names. */
    NSDictionary *trip = [self columnsOfTable:@"ZTRIP"];
    NSArray *expected = [NSArray arrayWithObjects:@"ZLATITUDE", @"ZLONGITUDE", @"ZLABEL", @"ZWHEN",
                                                  @"ZLATITUDE1", @"ZLONGITUDE1", @"ZNAME", nil];
    for (NSString *column in expected)
        XCTAssertNotNil([trip objectForKey:column], @"%@ in %@", column, trip);
    XCTAssertEqualObjects([trip objectForKey:@"ZWHEN"], @"TIMESTAMP");
    XCTAssertEqualObjects([trip objectForKey:@"ZLABEL"], @"VARCHAR");
    XCTAssertEqual([trip count], [expected count] + 3, @"Z_PK, Z_ENT, Z_OPT and the elements: %@", trip);
}

#pragma mark - Asking inside

- (void)populatePlacesIn:(NSManagedObjectContext *)context
{
    [self insertPlace:@"lausanne" location:[NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithDouble:46.52], @"latitude", [NSNumber numberWithDouble:6.63], @"longitude",
        [NSNumber numberWithDouble:495], @"altitude", nil] into:context];
    [self insertPlace:@"geneva" location:location(46.2, 6.14) into:context];
    [self insertPlace:@"zurich" location:location(47.37, 8.54) into:context];
    [self insertPlace:@"nowhere" location:nil into:context];
    NSError *error = nil;
    XCTAssertTrue([context save:&error], @"%@", error);
}

- (void)testPredicatesAskForElements
{
    NSManagedObjectContext *context = [self context];
    [self populatePlacesIn:context];
    NSManagedObjectContext *reader = [self context];

    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude > 46.3" in:reader],
                          ([NSArray arrayWithObjects:@"lausanne", @"zurich", nil]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude BETWEEN {46, 46.6} AND location.longitude < 7" in:reader],
                          ([NSArray arrayWithObjects:@"geneva", @"lausanne", nil]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.altitude == nil" in:reader],
                          ([NSArray arrayWithObjects:@"geneva", @"nowhere", @"zurich", nil]),
                          @"an element no value has, and one of no composite, are nil");
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.altitude != nil" in:reader],
                          [NSArray arrayWithObject:@"lausanne"]);
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"NOT (location.latitude < 47)" in:reader],
                          [NSArray arrayWithObject:@"zurich"],
                          @"as SQL has it: nil < 47 is unknown, and so is its negation");
}

- (void)testNestedElementsAreAskedForToo
{
    NSManagedObjectContext *context = [self context];
    NSArray *labels = [NSArray arrayWithObjects:@"x", @"y", [NSNull null], nil];
    for (NSUInteger i = 0; i < [labels count]; i++) {
        NSManagedObject *trip = [NSEntityDescription insertNewObjectForEntityForName:@"Trip" inManagedObjectContext:context];
        [trip setValue:[NSString stringWithFormat:@"t%lu", (unsigned long)i] forKey:@"name"];
        if ([labels objectAtIndex:i] != [NSNull null])
            [trip setValue:[NSDictionary dictionaryWithObject:[NSDictionary dictionaryWithObject:[labels objectAtIndex:i] forKey:@"label"] forKey:@"meta"]
                    forKey:@"end"];
        [trip setValue:[NSDictionary dictionaryWithObject:[NSNumber numberWithDouble:(double)i] forKey:@"latitude"] forKey:@"start"];
    }
    XCTAssertTrue([context save:NULL]);
    NSManagedObjectContext *reader = [self context];

    XCTAssertEqualObjects([self namesOf:@"Trip" matching:@"end.meta.label == 'x'" in:reader], [NSArray arrayWithObject:@"t0"]);
    XCTAssertEqualObjects([self namesOf:@"Trip" matching:@"end.meta.label == nil" in:reader], [NSArray arrayWithObject:@"t2"]);
    XCTAssertEqualObjects([self namesOf:@"Trip" matching:@"start.latitude >= 1 AND end.meta.label BEGINSWITH 'y'" in:reader],
                          [NSArray arrayWithObject:@"t1"]);
}

- (void)testFetchesSortByAnElement
{
    NSManagedObjectContext *context = [self context];
    [self populatePlacesIn:context];
    NSManagedObjectContext *reader = [self context];

    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude != nil" arguments:nil sortedBy:@"location.latitude" ascending:NO in:reader],
                          ([NSArray arrayWithObjects:@"zurich", @"lausanne", @"geneva", nil]));
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.longitude > 6" arguments:nil sortedBy:@"location.longitude" ascending:YES in:reader],
                          ([NSArray arrayWithObjects:@"geneva", @"lausanne", @"zurich", nil]));
}

- (void)testAFetchLimitAppliesAfterTheElementsAreAskedFor
{
    NSManagedObjectContext *context = [self context];
    [self populatePlacesIn:context];
    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:@"Place"];
    [request setPredicate:[NSPredicate predicateWithFormat:@"location.latitude > 46"]];
    [request setSortDescriptors:[NSArray arrayWithObject:[NSSortDescriptor sortDescriptorWithKey:@"location.latitude" ascending:YES]]];
    [request setFetchLimit:2];

    NSManagedObjectContext *reader = [self context];
    XCTAssertEqualObjects([[reader executeFetchRequest:request error:NULL] valueForKey:@"name"],
                          ([NSArray arrayWithObjects:@"geneva", @"lausanne", nil]));
}

#pragma mark - Distances (CDDistance.h)

/* The haversine formula on a sphere of 6 371 008.8 m, worked out apart. */
- (void)testDistancesBetweenKnownPoints
{
    XCTAssertEqualWithAccuracy(CDDistanceBetween(46.52, 6.63, 46.2, 6.14), 51768.60918093736, 1e-6);
    XCTAssertEqualWithAccuracy(CDDistanceBetween(46.52, 6.63, 47.37, 8.54), 173071.20075603257, 1e-6);
    XCTAssertEqualWithAccuracy(CDDistanceBetween(0, 179.9, 0, -179.9), 22239.016046706758, 1e-6, @"across the 180th meridian");
    XCTAssertEqualWithAccuracy(CDDistanceBetween(0, 0, 0, 180), 20015114.442035925, 1e-6, @"half way round");
    XCTAssertEqual(CDDistanceBetween(46.52, 6.63, 46.52, 6.63), 0.0);
}

/* The function, evaluated in memory on both frameworks: nil for a place
   without a location, which compares as nil does. */
- (void)testTheDistanceEvaluatesInMemory
{
    NSManagedObjectContext *context = [self context];
    [self populatePlacesIn:context];
    NSArray *places = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Place"] error:NULL];
    NSString *fromLausanne = @"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 46.52, 6.63)";
    NSArray *(^names)(NSString *) = ^(NSString *format) {
        NSPredicate *predicate = [NSPredicate predicateWithFormat:[NSString stringWithFormat:format, fromLausanne]];
        return [[[places filteredArrayUsingPredicate:predicate] valueForKey:@"name"] sortedArrayUsingSelector:@selector(compare:)];
    };

    XCTAssertEqualObjects(names(@"%@ < 100000"), ([NSArray arrayWithObjects:@"geneva", @"lausanne", nil]));
    XCTAssertEqualObjects(names(@"%@ > 100000"), [NSArray arrayWithObject:@"zurich"]);
    XCTAssertEqualObjects(names(@"%@ != 51768"), ([NSArray arrayWithObjects:@"geneva", @"lausanne", @"nowhere", @"zurich", nil]));
    XCTAssertEqualObjects(names(@"%@ == nil"), [NSArray arrayWithObject:@"nowhere"]);

    NSExpression *expression = CDDistanceExpression(@"location", 46.52, 6.63);
    NSManagedObject *geneva = [[places filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"name == 'geneva'"]] lastObject];
    XCTAssertEqualWithAccuracy([[expression expressionValueWithObject:geneva context:nil] doubleValue], 51768.60918093736, 1e-6);
}

#if GNUSTEP

#pragma mark - The port's own: the atomic stores keep composites

- (void)testTheXMLStoreKeepsComposites
{
    NSURL *url = [NSURL fileURLWithPath:[[[self.storeURL path] stringByDeletingPathExtension] stringByAppendingPathExtension:@"xml"]];
    NSManagedObjectContext *context = [self contextWithStoreType:NSXMLStoreType URL:url];
    [self populatePlacesIn:context];

    NSManagedObjectContext *reader = [self contextWithStoreType:NSXMLStoreType URL:url];
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude > 46.3" in:reader],
                          ([NSArray arrayWithObjects:@"lausanne", @"zurich", nil]));
    NSArray *places = [reader executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Place"] error:NULL];
    NSManagedObject *geneva = [[places filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"name == 'geneva'"]] lastObject];
    XCTAssertEqualObjects([geneva valueForKey:@"location"], location(46.2, 6.14));
    [[NSFileManager defaultManager] removeItemAtURL:url error:NULL];
}

- (void)testTheInMemoryStoreKeepsComposites
{
    NSManagedObjectContext *context = [self contextWithStoreType:NSInMemoryStoreType URL:nil];
    [self populatePlacesIn:context];
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude > 46.3" arguments:nil sortedBy:@"location.latitude" ascending:YES in:context],
                          ([NSArray arrayWithObjects:@"lausanne", @"zurich", nil]));
}

#pragma mark - The port's own: distances asked in SQL

- (void)populateFarPlacesIn:(NSManagedObjectContext *)context
{
    [self insertPlace:@"east" location:location(0, 179.9) into:context];
    [self insertPlace:@"west" location:location(0, -179.9) into:context];
    [self insertPlace:@"pole-a" location:location(89.9, 0) into:context];
    [self insertPlace:@"pole-b" location:location(89.9, 180) into:context];
    XCTAssertTrue([context save:NULL]);
}

/* What the fetch answers is what memory says, and it is answered in SQL. */
- (void)assertPlacesMatching:(NSString *)format are:(NSArray *)expected in:(NSManagedObjectContext *)context
{
    NSPredicate *predicate = [NSPredicate predicateWithFormat:format];
    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:@"Place"];
    [request setPredicate:predicate];
    NSArray *found = [[[context executeFetchRequest:request error:NULL] valueForKey:@"name"] sortedArrayUsingSelector:@selector(compare:)];
    NSArray *all = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Place"] error:NULL];
    NSArray *inMemory = [[[all filteredArrayUsingPredicate:predicate] valueForKey:@"name"] sortedArrayUsingSelector:@selector(compare:)];

    XCTAssertEqualObjects(found, expected, @"%@", format);
    XCTAssertEqualObjects(inMemory, expected, @"%@ in memory", format);
    id store = [[[context persistentStoreCoordinator] persistentStores] firstObject];
    XCTAssertTrue([store _answersFetchRequestInDatabase:request], @"%@", format);
}

- (void)testDistancePredicatesAreAskedInSQL
{
    NSManagedObjectContext *context = [self context];
    [self populatePlacesIn:context];
    [self populateFarPlacesIn:context];
    NSManagedObjectContext *reader = [self context];
    NSString *from = @"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 46.52, 6.63)";

    [self assertPlacesMatching:[from stringByAppendingString:@" < 100000"] are:([NSArray arrayWithObjects:@"geneva", @"lausanne", nil]) in:reader];
    [self assertPlacesMatching:[from stringByAppendingString:@" <= 100000 AND name != 'lausanne'"] are:[NSArray arrayWithObject:@"geneva"] in:reader];
    [self assertPlacesMatching:[from stringByAppendingString:@" BETWEEN {100000, 200000}"] are:[NSArray arrayWithObject:@"zurich"] in:reader];
    [self assertPlacesMatching:[@"100000 > " stringByAppendingString:from] are:([NSArray arrayWithObjects:@"geneva", @"lausanne", nil]) in:reader];
    [self assertPlacesMatching:[from stringByAppendingString:@" == nil"] are:[NSArray arrayWithObject:@"nowhere"] in:reader];
    [self assertPlacesMatching:[NSString stringWithFormat:@"%@ != 51768 AND %@ > 1000000", from, from]
                           are:([NSArray arrayWithObjects:@"east", @"pole-a", @"pole-b", @"west", nil]) in:reader];

    /* The bounding box minds the 180th meridian and the pole. */
    [self assertPlacesMatching:@"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 0, 179.9) < 50000"
                           are:([NSArray arrayWithObjects:@"east", @"west", nil]) in:reader];
    [self assertPlacesMatching:@"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 89.9, 0) < 50000"
                           are:([NSArray arrayWithObjects:@"pole-a", @"pole-b", nil]) in:reader];
}

/* The nearest first: a dictionary request sorted by its distance. */
- (void)testTheNearestComeFirst
{
    NSManagedObjectContext *context = [self context];
    [self populatePlacesIn:context];
    NSExpressionDescription *distance = [[NSExpressionDescription alloc] init];
    [distance setName:@"distance"];
    [distance setExpression:CDDistanceExpression(@"location", 46.52, 6.63)];
    [distance setExpressionResultType:NSDoubleAttributeType];

    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:@"Place"];
    [request setResultType:NSDictionaryResultType];
    [request setPropertiesToFetch:[NSArray arrayWithObjects:@"name", distance, nil]];
    [request setPredicate:[NSPredicate predicateWithFormat:@"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 46.52, 6.63) < 500000"]];
    [request setSortDescriptors:[NSArray arrayWithObject:[NSSortDescriptor sortDescriptorWithKey:@"distance" ascending:YES]]];
    [request setFetchLimit:2];

    NSManagedObjectContext *reader = [self context];
    NSError *error = nil;
    NSArray *rows = [reader executeFetchRequest:request error:&error];
    XCTAssertEqualObjects([rows valueForKey:@"name"], ([NSArray arrayWithObjects:@"lausanne", @"geneva", nil]), @"%@", error);
    XCTAssertEqualWithAccuracy([[[rows lastObject] objectForKey:@"distance"] doubleValue], 51768.60918093736, 1e-6);
}

#endif

@end
