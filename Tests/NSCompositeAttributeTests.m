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
    NSString *directory = [[self.storeURL path] stringByDeletingLastPathComponent];
    NSString *stem = [[[self.storeURL path] lastPathComponent] stringByDeletingPathExtension];

    /* The store, and those made beside it (-storeURLNamed:). */
    for (NSString *file in [manager contentsOfDirectoryAtPath:directory error:NULL])
        if ([file hasPrefix:stem])
            [manager removeItemAtPath:[directory stringByAppendingPathComponent:file] error:NULL];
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

#pragma mark - Defaults and indexes, as Apple's

/* Apple's: "Unsupported default value for composite. Must be an
   NSDictionary." - nil too. */
- (void)testTheDefaultIsADictionary
{
    NSCompositeAttributeDescription *here = locationAttribute(@"location");

    XCTAssertThrowsSpecificNamed([here setDefaultValue:@"here"], NSException, NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([here setDefaultValue:nil], NSException, NSInvalidArgumentException);
    XCTAssertNoThrow([here setDefaultValue:location(46.5, 6.6)]);
    XCTAssertEqualObjects([here defaultValue], location(46.5, 6.6));
}

- (void)testANewObjectHasTheDefault
{
    NSEntityDescription *place = [[self.model entitiesByName] objectForKey:@"Place"];
    [[[place attributesByName] objectForKey:@"location"] setDefaultValue:location(46.5, 6.6)];
    NSManagedObjectContext *context = [self context];
    NSManagedObject *object = [NSEntityDescription insertNewObjectForEntityForName:@"Place" inManagedObjectContext:context];

    XCTAssertEqualObjects([object valueForKey:@"location"], location(46.5, 6.6));
    [object setValue:@"here" forKey:@"name"];
    XCTAssertTrue([context save:NULL]);
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude == 46.5" in:[self context]], [NSArray arrayWithObject:@"here"]);
}

/* Apple's: "Can't create an index element with composite property". */
- (void)testACompositeIsNoIndexElement
{
    XCTAssertThrowsSpecificNamed(([[NSFetchIndexElementDescription alloc] initWithProperty:locationAttribute(@"location")
                                                                             collationType:NSFetchIndexElementTypeBinary]),
                                 NSException, NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed(([[NSFetchIndexElementDescription alloc] initWithProperty:locationAttribute(@"location")
                                                                             collationType:NSFetchIndexElementTypeRTree]),
                                 NSException, NSInvalidArgumentException);
}

#pragma mark - Migrating a point kept otherwise

/* Place(name, location): location a composite of latitude, longitude and,
   with altitude, altitude - or a Transformable dictionary of the same. */
static NSManagedObjectModel *pointModel(BOOL asComposite, BOOL altitude)
{
    NSAttributeDescription *point;

    if (asComposite) {
        NSMutableArray *elements = [NSMutableArray arrayWithObjects:
            attribute(@"latitude", NSDoubleAttributeType), attribute(@"longitude", NSDoubleAttributeType), nil];
        if (altitude)
            [elements addObject:attribute(@"altitude", NSDoubleAttributeType)];
        point = composite(@"location", elements);
    } else {
        point = attribute(@"location", NSTransformableAttributeType);
        /* NSSecureUnarchiveFromDataTransformerName, which GNUstep's base
           does not declare. */
        [point setValueTransformerName:@"NSSecureUnarchiveFromData"];
        [point setAttributeValueClassName:@"NSDictionary"];
    }

    NSEntityDescription *place = [[NSEntityDescription alloc] init];
    [place setName:@"Place"];
    [place setManagedObjectClassName:@"NSManagedObject"];
    [place setProperties:[NSArray arrayWithObjects:attribute(@"name", NSStringAttributeType), point, nil]];
    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:[NSArray arrayWithObject:place]];
    return model;
}

static NSDictionary *lausanne(BOOL altitude)
{
    NSMutableDictionary *point = [NSMutableDictionary dictionaryWithDictionary:location(46.52, 6.63)];
    if (altitude)
        [point setObject:[NSNumber numberWithDouble:495] forKey:@"altitude"];
    return point;
}

/* A store of model with lausanne, and nowhere without a point. */
- (void)makeStoreAt:(NSURL *)url model:(NSManagedObjectModel *)model altitude:(BOOL)altitude
{
    NSPersistentStoreCoordinator *coordinator = [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    NSError *error = nil;
    NSPersistentStore *store = [coordinator addPersistentStoreWithType:NSSQLiteStoreType configuration:nil URL:url options:nil error:&error];
    XCTAssertNotNil(store, @"%@", error);
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSMainQueueConcurrencyType];
    [context setPersistentStoreCoordinator:coordinator];
    [self insertPlace:@"lausanne" location:lausanne(altitude) into:context];
    [self insertPlace:@"nowhere" location:nil into:context];
    XCTAssertTrue([context save:&error], @"%@", error);
    XCTAssertTrue([coordinator removePersistentStore:store error:&error], @"%@", error);
}

/* name -> location (NSNull for none) of the places of a store. */
- (NSDictionary *)pointsAt:(NSURL *)url model:(NSManagedObjectModel *)model options:(NSDictionary *)options
{
    NSPersistentStoreCoordinator *coordinator = [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    NSError *error = nil;
    NSPersistentStore *store = [coordinator addPersistentStoreWithType:NSSQLiteStoreType configuration:nil URL:url options:options error:&error];
    XCTAssertNotNil(store, @"%@", error);
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSMainQueueConcurrencyType];
    [context setPersistentStoreCoordinator:coordinator];
    NSMutableDictionary *points = [NSMutableDictionary dictionary];
    for (NSManagedObject *place in [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Place"] error:&error]) {
        id point = [place valueForKey:@"location"];
        [points setObject:(point != nil) ? point : [NSNull null] forKey:[place valueForKey:@"name"]];
    }
    [coordinator removePersistentStore:store error:NULL];
    return points;
}

- (NSURL *)storeURLNamed:(NSString *)name
{
    NSURL *url = [NSURL fileURLWithPath:[[[self.storeURL path] stringByDeletingPathExtension] stringByAppendingFormat:@"-%@.sqlite", name]];
    for (NSString *suffix in [NSArray arrayWithObjects:@"", @"-wal", @"-shm", nil])
        [[NSFileManager defaultManager] removeItemAtPath:[[url path] stringByAppendingString:suffix] error:NULL];
    return url;
}

/* Inferred, as Apple's are: a composite's elements are mapped by their key
   paths, from the source's where it has them; a Transformable becoming a
   composite, or one becoming the other, maps nothing - so a lightweight
   migration loses the point, as Apple's does. */
- (void)testALightweightMigrationMapsElementsByKeyPath
{
    NSError *error = nil;
    NSMappingModel *added = [NSMappingModel inferredMappingModelForSourceModel:pointModel(YES, NO) destinationModel:pointModel(YES, YES) error:&error];
    NSArray *mappings = [[[added entityMappings] firstObject] attributeMappings];
    NSMutableDictionary *expressions = [NSMutableDictionary dictionary];

    XCTAssertNotNil(added, @"%@", error);
    for (NSPropertyMapping *mapping in mappings)
        [expressions setObject:([mapping valueExpression] != nil) ? [[mapping valueExpression] description] : @"nil" forKey:[mapping name]];
    XCTAssertEqualObjects([expressions objectForKey:@"location.latitude"], @"FUNCTION($source, \"valueForKey:\" , \"location.latitude\")");
    XCTAssertEqualObjects([expressions objectForKey:@"location.altitude"], @"nil");
    XCTAssertNil([expressions objectForKey:@"location"]);

    NSMappingModel *wrapped = [NSMappingModel inferredMappingModelForSourceModel:pointModel(NO, NO) destinationModel:pointModel(YES, NO) error:&error];
    for (NSPropertyMapping *mapping in [[[wrapped entityMappings] firstObject] attributeMappings])
        if ([[mapping name] hasPrefix:@"location"])
            XCTAssertNil([mapping valueExpression], @"%@", [mapping name]);

    NSDictionary *options = [NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithBool:YES], NSMigratePersistentStoresAutomaticallyOption,
                                                                       [NSNumber numberWithBool:YES], NSInferMappingModelAutomaticallyOption, nil];
    NSURL *url = [self storeURLNamed:@"lightweight"];
    [self makeStoreAt:url model:pointModel(YES, YES) altitude:YES];
    XCTAssertEqualObjects([self pointsAt:url model:pointModel(YES, NO) options:options],
                          ([NSDictionary dictionaryWithObjectsAndKeys:lausanne(NO), @"lausanne", [NSNull null], @"nowhere", nil]),
                          @"altitude dropped, the rest kept");

    url = [self storeURLNamed:@"lightweight-wrapped"];
    [self makeStoreAt:url model:pointModel(NO, NO) altitude:NO];
    XCTAssertEqualObjects([self pointsAt:url model:pointModel(YES, NO) options:options],
                          ([NSDictionary dictionaryWithObjectsAndKeys:[NSNull null], @"lausanne", [NSNull null], @"nowhere", nil]));
}

/* A mapping that says so moves the point - $source.location, the
   Transformable's dictionary - into the composite, and back, with an
   altitude or without. */
- (void)testAnExplicitMappingMovesAPointBetweenATransformableAndAComposite
{
    BOOL flags[2] = { NO, YES };

    for (int a = 0; a < 2; a++)
        for (int c = 0; c < 2; c++) {
            BOOL altitude = flags[a], toComposite = flags[c];
            NSManagedObjectModel *source = pointModel(!toComposite, altitude), *destination = pointModel(toComposite, altitude);
            NSURL *from = [self storeURLNamed:[NSString stringWithFormat:@"from-%d-%d", a, c]];
            NSURL *to = [self storeURLNamed:[NSString stringWithFormat:@"to-%d-%d", a, c]];
            [self makeStoreAt:from model:source altitude:altitude];

            NSEntityMapping *places = [[NSEntityMapping alloc] init];
            [places setName:@"PlaceToPlace"];
            [places setMappingType:NSCopyEntityMappingType];
            [places setSourceEntityName:@"Place"];
            [places setDestinationEntityName:@"Place"];
            [places setSourceEntityVersionHash:[[[source entitiesByName] objectForKey:@"Place"] versionHash]];
            [places setDestinationEntityVersionHash:[[[destination entitiesByName] objectForKey:@"Place"] versionHash]];
            [places setSourceExpression:[NSExpression expressionWithFormat:
                @"FETCH(FUNCTION($manager, 'fetchRequestForSourceEntityNamed:predicateString:', 'Place', 'TRUEPREDICATE'), FUNCTION($manager, 'sourceContext'), NO)"]];
            NSMutableArray *attributes = [NSMutableArray array];
            for (NSString *name in [NSArray arrayWithObjects:@"name", @"location", nil]) {
                NSPropertyMapping *mapping = [[NSPropertyMapping alloc] init];
                [mapping setName:name];
                [mapping setValueExpression:[NSExpression expressionWithFormat:[@"$source." stringByAppendingString:name]]];
                [attributes addObject:mapping];
            }
            [places setAttributeMappings:attributes];
            NSMappingModel *mapping = [[NSMappingModel alloc] init];
            [mapping setEntityMappings:[NSArray arrayWithObject:places]];

            NSMigrationManager *manager = [[NSMigrationManager alloc] initWithSourceModel:source destinationModel:destination];
            NSError *error = nil;
            XCTAssertTrue([manager migrateStoreFromURL:from type:NSSQLiteStoreType options:nil withMappingModel:mapping
                                      toDestinationURL:to destinationType:NSSQLiteStoreType destinationOptions:nil error:&error],
                          @"%@", error);
            XCTAssertEqualObjects([self pointsAt:to model:destination options:nil],
                                  ([NSDictionary dictionaryWithObjectsAndKeys:lausanne(altitude), @"lausanne", [NSNull null], @"nowhere", nil]),
                                  @"altitude %d, to the composite %d", altitude, toComposite);
        }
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

#pragma mark - The port's own: an element of a composite in an index

- (NSFetchIndexElementDescription *)element:(NSString *)keyPath ofEntity:(NSString *)entity type:(NSFetchIndexElementType)type
{
    NSEntityDescription *described = [[self.model entitiesByName] objectForKey:entity];
    NSString *name = [[keyPath componentsSeparatedByString:@"."] objectAtIndex:0];

    return [NSFetchIndexElementDescription cd_indexElementWithKeyPath:keyPath
                                                          ofComposite:[[described attributesByName] objectForKey:name]
                                                        collationType:type];
}

/* Place gets byPoint, of location.latitude and location.longitude. */
- (void)indexPlacesByPoint:(NSFetchIndexElementType)type
{
    NSArray *elements = [NSArray arrayWithObjects:
        [self element:@"location.latitude" ofEntity:@"Place" type:type],
        [self element:@"location.longitude" ofEntity:@"Place" type:type], nil];
    NSFetchIndexDescription *index = [[NSFetchIndexDescription alloc] initWithName:@"byPoint" elements:elements];

    [[[self.model entitiesByName] objectForKey:@"Place"] setIndexes:[NSArray arrayWithObject:index]];
}

- (void)testAnElementIsIndexedByItsKeyPath
{
    NSFetchIndexElementDescription *latitude = [self element:@"location.latitude" ofEntity:@"Place" type:NSFetchIndexElementTypeRTree];

    XCTAssertEqualObjects([latitude propertyName], @"location.latitude");
    XCTAssertEqualObjects([[latitude property] name], @"latitude");
    XCTAssertEqual([latitude collationType], NSFetchIndexElementTypeRTree, @"a Double, which an R-tree of a point's may be");
    XCTAssertNoThrow([self element:@"end.meta.label" ofEntity:@"Trip" type:NSFetchIndexElementTypeBinary], @"nested");
    XCTAssertThrowsSpecificNamed([self element:@"end.meta.label" ofEntity:@"Trip" type:NSFetchIndexElementTypeRTree],
                                 NSException, NSInvalidArgumentException, @"an R-tree holds numbers");
    XCTAssertThrowsSpecificNamed([self element:@"end.meta" ofEntity:@"Trip" type:NSFetchIndexElementTypeBinary],
                                 NSException, NSInvalidArgumentException, @"a composite is no element");
    XCTAssertThrowsSpecificNamed([self element:@"location.nowhere" ofEntity:@"Place" type:NSFetchIndexElementTypeBinary],
                                 NSException, NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([self element:@"location" ofEntity:@"Place" type:NSFetchIndexElementTypeBinary],
                                 NSException, NSInvalidArgumentException);

    [self indexPlacesByPoint:NSFetchIndexElementTypeRTree];
    NSManagedObjectModel *copy = [NSKeyedUnarchiver unarchiveObjectWithData:[NSKeyedArchiver archivedDataWithRootObject:self.model]];
    NSFetchIndexDescription *index = [[[[copy entitiesByName] objectForKey:@"Place"] indexes] firstObject];

    XCTAssertEqualObjects([[index elements] valueForKey:@"propertyName"],
                          ([NSArray arrayWithObjects:@"location.latitude", @"location.longitude", nil]));
    XCTAssertEqualObjects([[[index elements] lastObject] valueForKeyPath:@"property.name"], @"longitude");
}

/* name -> sql of the store's schema objects of a type. */
- (NSDictionary *)schemaObjectsOfType:(NSString *)type
{
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    sqlite3 *database = NULL;
    sqlite3_stmt *statement = NULL;

    sqlite3_open([[self.storeURL path] UTF8String], &database);
    sqlite3_prepare_v2(database, "SELECT name, sql FROM sqlite_master WHERE type = ? AND sql IS NOT NULL", -1, &statement, NULL);
    sqlite3_bind_text(statement, 1, [type UTF8String], -1, SQLITE_TRANSIENT);
    while (sqlite3_step(statement) == SQLITE_ROW)
        [result setObject:[NSString stringWithUTF8String:(const char *)sqlite3_column_text(statement, 1)]
                   forKey:[NSString stringWithUTF8String:(const char *)sqlite3_column_text(statement, 0)]];
    sqlite3_finalize(statement);
    sqlite3_close(database);
    return result;
}

/* The rows of a query on the store's file, each its columns joined by
   ",": made, or changed, beside the store. */
- (NSArray *)rowsOf:(NSString *)sql
{
    NSMutableArray *rows = [NSMutableArray array];
    sqlite3 *database = NULL;
    sqlite3_stmt *statement = NULL;

    sqlite3_open([[self.storeURL path] UTF8String], &database);
    XCTAssertEqual(sqlite3_prepare_v2(database, [sql UTF8String], -1, &statement, NULL), SQLITE_OK, @"%s", sqlite3_errmsg(database));
    while (sqlite3_step(statement) == SQLITE_ROW) {
        NSMutableArray *columns = [NSMutableArray array];
        int i;

        for (i = 0; i < sqlite3_column_count(statement); i++)
            [columns addObject:(sqlite3_column_text(statement, i) != NULL)
                ? [NSString stringWithUTF8String:(const char *)sqlite3_column_text(statement, i)] : @"NULL"];
        [rows addObject:[columns componentsJoinedByString:@","]];
    }
    sqlite3_finalize(statement);
    sqlite3_close(database);
    return rows;
}

- (void)testABinaryIndexOfElementsIsOfTheirColumns
{
    [self indexPlacesByPoint:NSFetchIndexElementTypeBinary];
    [self populatePlacesIn:[self context]];

    XCTAssertEqualObjects([[self schemaObjectsOfType:@"index"] objectForKey:@"Z_Place_byPoint"],
                          @"CREATE INDEX Z_Place_byPoint ON ZPLACE (ZLATITUDE COLLATE BINARY ASC, ZLONGITUDE COLLATE BINARY ASC)");
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude > 46.3" in:[self context]],
                          ([NSArray arrayWithObjects:@"lausanne", @"zurich", nil]));
}

/* An R-tree of the places that have a point, kept as they change. */
- (void)testAnRTreeKeepsThePoints
{
    [self indexPlacesByPoint:NSFetchIndexElementTypeRTree];
    NSManagedObjectContext *context = [self context];
    [self populatePlacesIn:context];
    NSString *points = @"SELECT ZNAME FROM ZPLACE WHERE Z_PK IN (SELECT Z_PK FROM Z_Place_byPoint) ORDER BY ZNAME";

    XCTAssertNotNil([[self schemaObjectsOfType:@"table"] objectForKey:@"Z_Place_byPoint"]);
    XCTAssertEqualObjects([self rowsOf:points], ([NSArray arrayWithObjects:@"geneva", @"lausanne", @"zurich", nil]),
                          @"none for nowhere, which has no point");

    NSArray *places = [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Place"] error:NULL];
    NSManagedObject *(^named)(NSString *) = ^(NSString *name) {
        return [[places filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"name == %@", name]] lastObject];
    };

    [named(@"geneva") setValue:nil forKey:@"location"];
    [named(@"nowhere") setValue:location(10, 20) forKey:@"location"];
    [named(@"zurich") setValue:location(-30, -40) forKey:@"location"];
    [context deleteObject:named(@"lausanne")];
    XCTAssertTrue([context save:NULL]);

    XCTAssertEqualObjects([self rowsOf:points], ([NSArray arrayWithObjects:@"nowhere", @"zurich", nil]));
    XCTAssertEqualObjects([self rowsOf:@"SELECT ZLATITUDE_MIN, ZLONGITUDE_MAX FROM Z_Place_byPoint, ZPLACE "
                                       @"WHERE Z_Place_byPoint.Z_PK = ZPLACE.Z_PK AND ZNAME = 'zurich'"],
                          [NSArray arrayWithObject:@"-30.0,-40.0"]);
}

/* Fetches that bound the point look in the R-tree first - a row taken out
   of it beside the store is not found by them - and find what memory
   does. */
- (void)testFetchesLookInTheRTree
{
    [self indexPlacesByPoint:NSFetchIndexElementTypeRTree];
    NSManagedObjectContext *context = [self context];
    [self populatePlacesIn:context];
    [self populateFarPlacesIn:context];
    [self insertPlace:@"half" location:[NSDictionary dictionaryWithObject:[NSNumber numberWithDouble:46.25] forKey:@"latitude"] into:context];
    XCTAssertTrue([context save:NULL]);
    NSManagedObjectContext *reader = [self context];
    NSString *from = @"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 46.52, 6.63)";

    /* half has no longitude, so no place in the R-tree: a predicate that
       asks nothing of longitudes finds it without. */
    [self assertPlacesMatching:@"location.latitude BETWEEN {46, 46.6}" are:([NSArray arrayWithObjects:@"geneva", @"half", @"lausanne", nil]) in:reader];
    [self assertPlacesMatching:@"location.latitude BETWEEN {46, 46.6} AND location.longitude > 0" are:([NSArray arrayWithObjects:@"geneva", @"lausanne", nil]) in:reader];
    [self assertPlacesMatching:@"location.latitude > 46.3 AND location.longitude < 7 AND name != 'x'" are:([NSArray arrayWithObjects:@"lausanne", @"pole-a", nil]) in:reader];
    [self assertPlacesMatching:@"46.3 >= location.latitude" are:([NSArray arrayWithObjects:@"east", @"geneva", @"half", @"west", nil]) in:reader];
    [self assertPlacesMatching:@"46.3 >= location.latitude AND location.longitude < 100" are:([NSArray arrayWithObjects:@"geneva", @"west", nil]) in:reader];
    [self assertPlacesMatching:@"location.longitude == 6.14" are:[NSArray arrayWithObject:@"geneva"] in:reader];
    [self assertPlacesMatching:[from stringByAppendingString:@" < 100000"] are:([NSArray arrayWithObjects:@"geneva", @"lausanne", nil]) in:reader];
    [self assertPlacesMatching:[from stringByAppendingString:@" BETWEEN {100000, 200000}"] are:[NSArray arrayWithObject:@"zurich"] in:reader];
    [self assertPlacesMatching:@"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 0, 179.9) < 50000"
                           are:([NSArray arrayWithObjects:@"east", @"west", nil]) in:reader];
    [self assertPlacesMatching:@"FUNCTION(location, 'cd_distanceToLatitude:longitude:', 89.9, 0) < 50000"
                           are:([NSArray arrayWithObjects:@"pole-a", @"pole-b", nil]) in:reader];

    [self rowsOf:@"DELETE FROM Z_Place_byPoint WHERE Z_PK IN (SELECT Z_PK FROM ZPLACE WHERE ZNAME = 'geneva')"];
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude < 46.3 AND location.latitude > 40 AND location.longitude > 0" in:reader],
                          [NSArray array], @"found in the R-tree");
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"location.latitude < 46.3 AND location.latitude > 40" in:reader],
                          ([NSArray arrayWithObjects:@"geneva", @"half", nil]), @"longitudes unbounded: not in the R-tree");
    XCTAssertEqualObjects([self namesOf:@"Place" matching:[from stringByAppendingString:@" < 100000"] in:reader], [NSArray arrayWithObject:@"lausanne"],
                          @"found in the R-tree");
    XCTAssertEqualObjects([self namesOf:@"Place" matching:@"(location.latitude < 46.3 AND location.latitude > 40 AND location.longitude > 0) OR name == 'x'" in:reader],
                          [NSArray arrayWithObject:@"geneva"], @"an OR bounds nothing");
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
