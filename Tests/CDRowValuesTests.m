/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.
   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */

/* CDRowValues, the framework's compact dictionary for a row's values and an
   object's saved ones, behaves as a dictionary does. FreeCoreData's own:
   there is nothing of it on Apple's. */

#import <XCTest/XCTest.h>
#import <CoreData/CoreData.h>

#ifdef GNUSTEP
#import "CDRowValues.h"

@interface CDRowValuesTests : XCTestCase
@end

@implementation CDRowValuesTests

static CDRowLayout *Layout(void)
{
    return [[CDRowLayout alloc] initWithKeys:@[ @"name", @"count", @"when", @"owner" ]];
}

- (void)testItAnswersAsADictionaryWithTheSameEntries
{
    CDRowValues *values = [CDRowValues newWithLayout:Layout()];
    NSMutableDictionary *expected = [NSMutableDictionary dictionary];
    XCTAssertEqual([values count], (NSUInteger)0);

    [values setObject:@"meter" forKey:@"name"];
    [values setObject:@7 forKey:@"count"];
    [values setObject:[NSNull null] forKey:@"owner"];
    [values setObject:@"aside" forKey:@"notInTheLayout"];
    [expected setObject:@"meter" forKey:@"name"];
    [expected setObject:@7 forKey:@"count"];
    [expected setObject:[NSNull null] forKey:@"owner"];
    [expected setObject:@"aside" forKey:@"notInTheLayout"];

    XCTAssertEqual([values count], (NSUInteger)4);
    XCTAssertEqualObjects(values, expected, @"equal to a dictionary of the same entries");
    XCTAssertNil([values objectForKey:@"when"], @"a key of the layout with no value");
    XCTAssertNil([values objectForKey:@"unknown"]);
    XCTAssertEqualObjects([values objectForKey:@"owner"], [NSNull null], @"NSNull is a value, not none");

    NSMutableSet *fast = [NSMutableSet set], *slow = [NSMutableSet set];
    for (id key in values) [fast addObject:key];
    for (id key in [[values keyEnumerator] allObjects]) [slow addObject:key];
    XCTAssertEqualObjects(fast, [NSSet setWithArray:[expected allKeys]]);
    XCTAssertEqualObjects(slow, fast);

    [values removeObjectForKey:@"count"];
    [values removeObjectForKey:@"notInTheLayout"];
    [values removeObjectForKey:@"when"];
    XCTAssertEqual([values count], (NSUInteger)2);
    XCTAssertEqualObjects([NSSet setWithArray:[values allKeys]], ([NSSet setWithObjects:@"name", @"owner", nil]));
}

- (void)testAValueSetAgainReplacesIt
{
    CDRowValues *values = [CDRowValues newWithLayout:Layout()];
    [values setObject:@1 forKey:@"count"];
    [values setObject:@2 forKey:@"count"];
    XCTAssertEqual([values count], (NSUInteger)1);
    XCTAssertEqualObjects([values objectForKey:@"count"], @2);
    XCTAssertThrows([values setObject:nil forKey:@"count"]);
}

- (void)testACopyIsItsOwn
{
    CDRowValues *values = [CDRowValues newWithLayout:Layout()];
    [values setObject:@"meter" forKey:@"name"];
    [values setObject:@"aside" forKey:@"notInTheLayout"];
    NSMutableDictionary *copy = [values mutableCopy];
    NSDictionary *frozen = [values copy];
    XCTAssertTrue([copy isKindOfClass:[CDRowValues class]], @"compact too");
    [copy setObject:@"other" forKey:@"name"];
    [copy removeObjectForKey:@"notInTheLayout"];
    XCTAssertEqualObjects([values objectForKey:@"name"], @"meter", @"the original unchanged");
    XCTAssertEqualObjects([values objectForKey:@"notInTheLayout"], @"aside");
    XCTAssertEqualObjects(frozen, values);

    [values removeAllObjects];
    XCTAssertEqual([values count], (NSUInteger)0);
    XCTAssertEqual([frozen count], (NSUInteger)2);
}

- (void)testARowCopiedForAnEntityIsCompactOnceTheEntityIsInUse
{
    NSEntityDescription *item = [[NSEntityDescription alloc] init];
    [item setName:@"Item"];
    NSAttributeDescription *name = [[NSAttributeDescription alloc] init];
    [name setName:@"name"];
    [name setAttributeType:NSStringAttributeType];
    [item setProperties:@[ name ]];
    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:@[ item ]];
    NSDictionary *row = @{ @"name": @"meter" };

    NSDictionary *before = [CDRowValues newCopyOf:row forEntity:item];
    XCTAssertFalse([before isKindOfClass:[CDRowValues class]], @"no layout until it is in use");
    XCTAssertEqualObjects(before, row);

    NSPersistentStoreCoordinator *psc = [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
    XCTAssertNotNil(psc);
    NSDictionary *after = [CDRowValues newCopyOf:row forEntity:item];
    XCTAssertTrue([after isKindOfClass:[CDRowValues class]]);
    XCTAssertEqualObjects(after, row);
}

@end
#endif
