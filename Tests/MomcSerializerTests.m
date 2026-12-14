/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
/* MomcSerializerTests - CDModelSerializer round-trip.

   The serializer is CDModelCompiler's inverse and the foundation of the
   ModelBuilder editor's save path: compile(serialize(model)) must
   reproduce the model, and serialize must be deterministic.  The rich
   fixture below exercises every schema feature the pair supports:
   all attribute types with defaults, transformable metadata, derived
   attributes (function, key path, now()), transient, UUID/URI,
   relationships (to-one/to-many/ordered/min/max/delete rules/inverses),
   entity inheritance, abstract, versionHashModifier, uniqueness
   constraints, entity- and property-level userInfo, configurations,
   and fetch request templates with predicate and limit.

   These tests compile the SAME compiler/serializer sources on macOS
   against Apple CoreData, so the XML the editor writes stays loadable
   by Xcode's toolchain and vice versa. */

#import <XCTest/XCTest.h>
#import <CoreData/CoreData.h>
#import "CDModelCompiler.h"
#import "CDModelSerializer.h"

static NSString *const kRichModelXML = @""
"<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
"<model type=\"com.apple.IDECoreDataModeler.DataModel\" documentVersion=\"1.0\" sourceLanguage=\"Objective-C\">\n"
"  <entity name=\"Article\" representedClassName=\"NSManagedObject\" versionHashModifier=\"v2\" elementID=\"Post\" syncable=\"YES\">\n"
"    <attribute name=\"title\" attributeType=\"String\" defaultValueString=\"Untitled\" preserveAfterDeletion=\"YES\" minValueString=\"1\" maxValueString=\"80\" regularExpressionString=\".+\"/>\n"
"    <attribute name=\"titleUpper\" optional=\"YES\" attributeType=\"String\" derived=\"YES\" derivationExpression=\"uppercase:(title)\"/>\n"
"    <attribute name=\"titleCopy\" optional=\"YES\" attributeType=\"String\" derived=\"YES\" derivationExpression=\"title\"/>\n"
"    <attribute name=\"stamp\" optional=\"YES\" attributeType=\"Date\" derived=\"YES\" derivationExpression=\"now()\"/>\n"
"    <attribute name=\"wordCount\" optional=\"YES\" attributeType=\"Integer 32\" defaultValueString=\"7\" elementID=\"wc\" usesScalarValueType=\"YES\" minValueString=\"0\" maxValueString=\"100000\"/>\n"
"    <attribute name=\"rating\" optional=\"YES\" attributeType=\"Double\" defaultValueString=\"1.5\"/>\n"
"    <attribute name=\"price\" optional=\"YES\" attributeType=\"Decimal\" defaultValueString=\"9.99\"/>\n"
"    <attribute name=\"published\" optional=\"YES\" attributeType=\"Boolean\" defaultValueString=\"YES\"/>\n"
"    <attribute name=\"createdAt\" optional=\"YES\" attributeType=\"Date\" defaultDateTimeInterval=\"631152000\" minDateTimeInterval=\"100\" maxDateTimeInterval=\"631152000\"/>\n"
"    <attribute name=\"externalID\" optional=\"YES\" attributeType=\"UUID\"/>\n"
"    <attribute name=\"homepage\" optional=\"YES\" attributeType=\"URI\"/>\n"
"    <attribute name=\"blob\" optional=\"YES\" attributeType=\"Binary\"/>\n"
"    <attribute name=\"attachment\" optional=\"YES\" attributeType=\"Binary\" allowsExternalBinaryDataStorage=\"YES\"/>\n"
"    <attribute name=\"payload\" optional=\"YES\" attributeType=\"Transformable\" valueTransformerName=\"NSSecureUnarchiveFromData\" customClassName=\"NSDictionary\"/>\n"
"    <attribute name=\"keywords\" optional=\"YES\" attributeType=\"Transformable\">\n"
"      <userInfo>\n"
"        <entry key=\"CDArrayElementType\" value=\"String\"/>\n"
"      </userInfo>\n"
"    </attribute>\n"
"    <attribute name=\"cached\" optional=\"YES\" transient=\"YES\" versionHashModifier=\"pv1\" attributeType=\"String\">\n"
"      <userInfo>\n"
"        <entry key=\"note\" value=\"per-property info\"/>\n"
"      </userInfo>\n"
"    </attribute>\n"
"    <relationship name=\"author\" optional=\"YES\" maxCount=\"1\" deletionRule=\"Nullify\" destinationEntity=\"Author\" inverseName=\"articles\" inverseEntity=\"Author\"/>\n"
"    <userInfo>\n"
"      <entry key=\"team\" value=\"docs\"/>\n"
"    </userInfo>\n"
"  </entity>\n"
"  <entity name=\"Author\" representedClassName=\"NSManagedObject\" codeGenerationType=\"class\" syncable=\"YES\">\n"
"    <attribute name=\"name\" attributeType=\"String\"/>\n"
"    <relationship name=\"articles\" optional=\"YES\" toMany=\"YES\" ordered=\"YES\" minCount=\"1\" maxCount=\"12\" deletionRule=\"Cascade\" elementID=\"posts\" destinationEntity=\"Article\" inverseName=\"author\" inverseEntity=\"Article\">\n"
"      <userInfo>\n"
"        <entry key=\"hint\" value=\"ordered shelf\"/>\n"
"      </userInfo>\n"
"    </relationship>\n"
"    <relationship name=\"muse\" optional=\"YES\" transient=\"YES\" maxCount=\"1\" deletionRule=\"No Action\" destinationEntity=\"Author\"/>\n"
"    <uniquenessConstraints>\n"
"      <uniquenessConstraint>\n"
"        <constraint value=\"name\"/>\n"
"      </uniquenessConstraint>\n"
"    </uniquenessConstraints>\n"
"  </entity>\n"
"  <entity name=\"FeaturedArticle\" representedClassName=\"NSManagedObject\" parentEntity=\"Article\" syncable=\"YES\">\n"
"    <attribute name=\"badge\" optional=\"YES\" attributeType=\"String\"/>\n"
"  </entity>\n"
"  <entity name=\"Ghost\" representedClassName=\"NSManagedObject\" isAbstract=\"YES\" syncable=\"YES\">\n"
"    <attribute name=\"ectoplasm\" optional=\"YES\" attributeType=\"Float\" defaultValueString=\"0.5\"/>\n"
"  </entity>\n"
"  <configuration name=\"Publishing\">\n"
"    <memberEntity name=\"Article\"/>\n"
"    <memberEntity name=\"Author\"/>\n"
"    <memberEntity name=\"FeaturedArticle\"/>\n"
"  </configuration>\n"
"  <fetchRequest name=\"LongArticles\" entity=\"Article\" predicateString=\"wordCount &gt; 100\" fetchLimit=\"5\" fetchBatchSize=\"20\" resultType=\"2\" includeSubentities=\"YES\" includePropertyValues=\"YES\" returnObjectsAsFaults=\"NO\" includesPendingChanges=\"YES\" returnDistinctResults=\"YES\"/>\n"
"</model>\n";

@interface MomcSerializerTests : XCTestCase

@property (nonatomic, strong) NSString *scratchDir;

@end

@implementation MomcSerializerTests

- (void)setUp
{
    self.scratchDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"CDSerializerTests-%@", [[NSProcessInfo processInfo] globallyUniqueString]]];
    [[NSFileManager defaultManager] createDirectoryAtPath:self.scratchDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
}

- (void)tearDown
{
    [[NSFileManager defaultManager] removeItemAtPath:self.scratchDir error:NULL];
}

- (NSManagedObjectModel *)compileXML:(NSString *)xml named:(NSString *)name
{
    NSString *modelDir = [self.scratchDir stringByAppendingPathComponent:
        [name stringByAppendingPathExtension:@"xcdatamodel"]];
    [[NSFileManager defaultManager] createDirectoryAtPath:modelDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    NSError *error = nil;
    XCTAssertTrue([xml writeToFile:[modelDir stringByAppendingPathComponent:@"contents"]
                        atomically:YES
                          encoding:NSUTF8StringEncoding
                             error:&error], @"write failed: %@", error);
    NSManagedObjectModel *model = [CDModelCompiler compileModelAtPath:modelDir error:&error];
    XCTAssertNotNil(model, @"compile of %@ failed: %@", name, error);
    return model;
}

/* A model compiled as an XML property list is the same model: it is what
   a reader without binary property lists (Cappuccino) is given. */
- (void)testAModelCompiledAsXMLReadsBackTheSame
{
    NSManagedObjectModel *original = [self compileXML:kRichModelXML named:@"asXML"];
    NSString *source = [self.scratchDir stringByAppendingPathComponent:@"asXML.xcdatamodel"];
    NSString *xmlPath = [self.scratchDir stringByAppendingPathComponent:@"asXML.mom"];
    NSString *binaryPath = [self.scratchDir stringByAppendingPathComponent:@"asBinary.mom"];
    NSError *error = nil;

    XCTAssertTrue([CDModelCompiler compileModelSourceAtPath:source
                                                     toPath:xmlPath
                                                     format:NSPropertyListXMLFormat_v1_0
                                                      error:&error], @"%@", error);
    XCTAssertTrue([CDModelCompiler compileModelSourceAtPath:source
                                                     toPath:binaryPath
                                                      error:&error], @"%@", error);

    NSData *xml = [NSData dataWithContentsOfFile:xmlPath];
    NSData *binary = [NSData dataWithContentsOfFile:binaryPath];
    XCTAssertTrue([xml length] > 5 && memcmp([xml bytes], "<?xml", 5) == 0,
                  @"an XML property list");
    XCTAssertTrue([binary length] > 6 && memcmp([binary bytes], "bplist", 6) == 0,
                  @"the binary one unless asked");

    /* Read back, it is the model the binary archive gives.  (Not compared
       with the model in memory: on GNUstep a function expression describes
       itself otherwise once it has been archived, and a derived
       attribute's hash with it, whatever the archive's format.) */
    NSManagedObjectModel *read = [[NSManagedObjectModel alloc]
        initWithContentsOfURL:[NSURL fileURLWithPath:xmlPath]];
    NSManagedObjectModel *readBinary = [[NSManagedObjectModel alloc]
        initWithContentsOfURL:[NSURL fileURLWithPath:binaryPath]];
    XCTAssertNotNil(read);
    XCTAssertNotNil(readBinary);
    XCTAssertEqual([[read entities] count], [[original entities] count]);
    for (NSEntityDescription *entity in [readBinary entities]) {
        NSEntityDescription *readEntity = [[read entitiesByName] objectForKey:[entity name]];

        XCTAssertEqual([[readEntity properties] count], [[entity properties] count], @"%@", [entity name]);
        for (NSPropertyDescription *property in [entity properties])
            XCTAssertEqualObjects([[[readEntity propertiesByName] objectForKey:[property name]] versionHash],
                                  [property versionHash], @"%@.%@", [entity name], [property name]);
    }
    XCTAssertEqualObjects([read entityVersionHashesByName],
                          [readBinary entityVersionHashesByName]);
    XCTAssertEqualObjects([[[read entitiesByName] objectForKey:@"Article"] versionHashModifier], @"v2");
}

- (void)testRoundTripReproducesTheModel
{
    NSManagedObjectModel *original = [self compileXML:kRichModelXML named:@"original"];

    NSError *error = nil;
    NSString *serialized = [CDModelSerializer contentsXMLForModel:original error:&error];
    XCTAssertNotNil(serialized, @"serialize failed: %@", error);

    NSManagedObjectModel *reparsed = [self compileXML:serialized named:@"reparsed"];

    /* Same entity set. */
    NSArray *names = [[[original entitiesByName] allKeys] sortedArrayUsingSelector:@selector(compare:)];
    XCTAssertEqualObjects(names,
        [[[reparsed entitiesByName] allKeys] sortedArrayUsingSelector:@selector(compare:)]);

    /* The strongest single check: identical version hashes entity by
       entity - the hash digests names, types, defaults, relationship
       shapes, inheritance and constraints. */
    for (NSString *name in names) {
        NSEntityDescription *a = [[original entitiesByName] objectForKey:name];
        NSEntityDescription *b = [[reparsed entitiesByName] objectForKey:name];
        XCTAssertEqualObjects([a versionHash], [b versionHash],
                              @"version hash of %@ changed across round trip", name);
        XCTAssertEqual([a isAbstract], [b isAbstract]);
        XCTAssertEqualObjects([a versionHashModifier], [b versionHashModifier]);
        XCTAssertEqualObjects([[a superentity] name], [[b superentity] name]);
        XCTAssertEqualObjects([a userInfo], [b userInfo]);
        XCTAssertEqualObjects(
            [[[a propertiesByName] allKeys] sortedArrayUsingSelector:@selector(compare:)],
            [[[b propertiesByName] allKeys] sortedArrayUsingSelector:@selector(compare:)]);
    }

    /* Property details that the version hash may not digest. */
    NSEntityDescription *articleA = [[original entitiesByName] objectForKey:@"Article"];
    NSEntityDescription *articleB = [[reparsed entitiesByName] objectForKey:@"Article"];
    NSAttributeDescription *cachedB = [[articleB attributesByName] objectForKey:@"cached"];
    XCTAssertTrue([cachedB isTransient]);
    XCTAssertEqualObjects([cachedB versionHashModifier], @"pv1",
                          @"property-level versionHashModifier round-trips");
    XCTAssertEqualObjects([cachedB userInfo],
                          [[[articleA attributesByName] objectForKey:@"cached"] userInfo]);

    /* An array of values' mark, which the SQL stores read (userInfo's
       CDArrayElementType), is kept. */
    XCTAssertEqualObjects([[[[articleA attributesByName] objectForKey:@"keywords"] userInfo] objectForKey:@"CDArrayElementType"], @"String");
    XCTAssertEqualObjects([[[[articleB attributesByName] objectForKey:@"keywords"] userInfo] objectForKey:@"CDArrayElementType"], @"String");

    NSAttributeDescription *payloadB = [[articleB attributesByName] objectForKey:@"payload"];
    XCTAssertEqualObjects([payloadB valueTransformerName], @"NSSecureUnarchiveFromData");
    XCTAssertEqualObjects([payloadB attributeValueClassName], @"NSDictionary");

    NSAttributeDescription *titleB = [[articleB attributesByName] objectForKey:@"title"];
    XCTAssertEqualObjects([titleB defaultValue], @"Untitled");
    XCTAssertTrue([titleB preservesValueInHistoryOnDeletion],
                  @"preserveAfterDeletion round-trips (history tombstones)");
    XCTAssertTrue([[[articleB attributesByName] objectForKey:@"attachment"] allowsExternalBinaryDataStorage],
                  @"allowsExternalBinaryDataStorage round-trips");
    XCTAssertFalse([[[articleB attributesByName] objectForKey:@"blob"] allowsExternalBinaryDataStorage]);
    XCTAssertEqualObjects([[[articleB attributesByName] objectForKey:@"published"] defaultValue],
                          [NSNumber numberWithBool:YES]);
    XCTAssertEqualObjects([[[articleB attributesByName] objectForKey:@"createdAt"] defaultValue],
                          [NSDate dateWithTimeIntervalSinceReferenceDate:631152000]);

    NSEntityDescription *authorB = [[reparsed entitiesByName] objectForKey:@"Author"];
    NSRelationshipDescription *articlesB = [[authorB relationshipsByName] objectForKey:@"articles"];
    XCTAssertTrue([articlesB isToMany]);
    XCTAssertTrue([articlesB isOrdered]);
    XCTAssertEqual([articlesB minCount], (NSInteger)1);
    XCTAssertEqual([articlesB maxCount], (NSInteger)12);
    XCTAssertEqual([articlesB deleteRule], NSCascadeDeleteRule);
    XCTAssertEqualObjects([[articlesB destinationEntity] name], @"Article");
    XCTAssertEqualObjects([[articlesB inverseRelationship] name], @"author");
    XCTAssertEqualObjects([articlesB userInfo],
        [NSDictionary dictionaryWithObject:@"ordered shelf" forKey:@"hint"]);

    NSRelationshipDescription *museB = [[authorB relationshipsByName] objectForKey:@"muse"];
    XCTAssertTrue([museB isTransient]);
    XCTAssertEqual([museB deleteRule], NSNoActionDeleteRule);
    XCTAssertNil([museB inverseRelationship]);

    /* Derived attributes survive with their expressions. */
    NSDerivedAttributeDescription *upperB = (NSDerivedAttributeDescription *)
        [[articleB attributesByName] objectForKey:@"titleUpper"];
    XCTAssertTrue([upperB isKindOfClass:[NSDerivedAttributeDescription class]]);
    XCTAssertNotNil([upperB derivationExpression]);

    /* Constraints. */
    NSArray *constraints = [authorB uniquenessConstraints];
    XCTAssertEqual([constraints count], (NSUInteger)1);
    NSArray *firstConstraint = [constraints objectAtIndex:0];
    XCTAssertEqual([firstConstraint count], (NSUInteger)1);
    id member = [firstConstraint objectAtIndex:0];
    NSString *memberName =
        [member respondsToSelector:@selector(name)] ? [member name] : member;
    XCTAssertEqualObjects(memberName, @"name");

    /* Configurations. */
    XCTAssertEqualObjects(
        [[reparsed configurations] sortedArrayUsingSelector:@selector(compare:)],
        [[original configurations] sortedArrayUsingSelector:@selector(compare:)]);
    XCTAssertEqual([[reparsed entitiesForConfiguration:@"Publishing"] count], (NSUInteger)3);

    /* Renaming identifiers: elementID, on entities and properties alike,
       as Xcode writes them; unset ones report the current name. */
    XCTAssertEqualObjects([articleB renamingIdentifier], @"Post");
    NSAttributeDescription *wordCountB = [[articleB attributesByName] objectForKey:@"wordCount"];
    XCTAssertEqualObjects([wordCountB renamingIdentifier], @"wc");
    XCTAssertEqualObjects([articlesB renamingIdentifier], @"posts");
    XCTAssertEqualObjects([titleB renamingIdentifier], @"title",
                          @"unset renamingIdentifier falls back to the name");

    /* usesScalarValueType is codegen metadata carried by the compiler. */
    XCTAssertTrue([CDModelCompiler attributeUsesScalarValueType:wordCountB]);
    XCTAssertFalse([CDModelCompiler attributeUsesScalarValueType:titleB]);

    /* codeGenerationType is entity-level codegen metadata; absent means
       Manual/None and stays absent. */
    XCTAssertEqualObjects([CDModelCompiler entityCodeGenerationType:authorB], @"class");
    XCTAssertNil([CDModelCompiler entityCodeGenerationType:articleB]);

    /* Validation bounds become the canonical predicate shapes and are
       recognized back into Xcode's min/max/regex vocabulary. */
    NSDictionary *wordInfo = [CDModelCompiler validationInfoForAttribute:wordCountB];
    XCTAssertEqualObjects([wordInfo objectForKey:@"min"], @"0");
    XCTAssertEqualObjects([wordInfo objectForKey:@"max"], @"100000");
    NSDictionary *titleInfo = [CDModelCompiler validationInfoForAttribute:titleB];
    XCTAssertEqualObjects([titleInfo objectForKey:@"minLength"], @"1");
    XCTAssertEqualObjects([titleInfo objectForKey:@"maxLength"], @"80");
    XCTAssertEqualObjects([titleInfo objectForKey:@"regex"], @".+");
    NSDictionary *createdInfo = [CDModelCompiler validationInfoForAttribute:
        [[articleB attributesByName] objectForKey:@"createdAt"]];
    XCTAssertEqualObjects([createdInfo objectForKey:@"minDate"],
                          [NSDate dateWithTimeIntervalSinceReferenceDate:100]);
    XCTAssertEqualObjects([createdInfo objectForKey:@"maxDate"],
                          [NSDate dateWithTimeIntervalSinceReferenceDate:631152000]);

    /* Fetch request templates. */
    NSFetchRequest *template = [reparsed fetchRequestTemplateForName:@"LongArticles"];
    XCTAssertNotNil(template);
    XCTAssertEqualObjects([[template entity] name], @"Article");
    XCTAssertEqual([template fetchLimit], (NSUInteger)5);
    XCTAssertEqualObjects(
        [[template predicate] predicateFormat],
        [[[original fetchRequestTemplateForName:@"LongArticles"] predicate] predicateFormat]);

    /* Result shape, paging and the five flags (returnObjectsAsFaults is
       NO in the fixture, and is written as NO: left out it would come
       back as a fetch request's default, YES). */
    XCTAssertEqual([template resultType], NSDictionaryResultType);
    XCTAssertEqual([template fetchBatchSize], (NSUInteger)20);
    XCTAssertTrue([template includesSubentities]);
    XCTAssertTrue([template includesPropertyValues]);
    /* The fixture authors includesPendingChanges="YES", but Apple does
       not support YES with NSDictionaryResultType: a dictionary request
       reads the flag as NO on macOS, and the port mirrors that.  This
       assertion is the Mac arbitration of that clamp. */
    XCTAssertFalse([template includesPendingChanges]);
    XCTAssertTrue([template returnsDistinctResults]);
    XCTAssertFalse([template returnsObjectsAsFaults]);
}

/* "Preserve After Deletion" is preserveAfterDeletion, which is what
   Xcode's modeler writes and the only spelling Apple's momc reads: a
   model written by one toolchain means the same thing to the other.
   preserveValueOnDeletion, which this project invented and wrote for a
   while, means nothing to either - checked here so it cannot come back
   as a second, private spelling. */
static NSString *const kIndexedModelXML = @""
"<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
"<model type=\"com.apple.IDECoreDataModeler.DataModel\" documentVersion=\"1.0\" sourceLanguage=\"Objective-C\">\n"
"  <entity name=\"Note\" representedClassName=\"NSManagedObject\" syncable=\"YES\">\n"
"    <attribute name=\"lat\" optional=\"YES\" attributeType=\"Float\" usesScalarValueType=\"YES\"/>\n"
"    <attribute name=\"legacy\" optional=\"YES\" attributeType=\"String\" indexed=\"YES\"/>\n"
"    <attribute name=\"name\" optional=\"YES\" attributeType=\"String\"/>\n"
"    <attribute name=\"stamp\" optional=\"YES\" attributeType=\"Date\"/>\n"
"    <relationship name=\"folder\" optional=\"YES\" maxCount=\"1\" deletionRule=\"Nullify\" destinationEntity=\"Folder\" inverseName=\"notes\" inverseEntity=\"Folder\"/>\n"
"    <fetchIndex name=\"byName\">\n"
"      <fetchIndexElement property=\"name\" type=\"Binary\" order=\"ascending\"/>\n"
"    </fetchIndex>\n"
"    <fetchIndex name=\"byFolderNewest\" partialIndexPredicate=\"stamp != nil\">\n"
"      <fetchIndexElement property=\"folder\" type=\"Binary\" order=\"ascending\"/>\n"
"      <fetchIndexElement property=\"stamp\" type=\"Binary\" order=\"descending\"/>\n"
"    </fetchIndex>\n"
"    <fetchIndex name=\"byPlace\">\n"
"      <fetchIndexElement property=\"lat\" type=\"RTree\"/>\n"
"    </fetchIndex>\n"
"    <fetchIndex name=\"byLowerName\">\n"
"      <fetchIndexElement expression=\"lowercase:(name)\" expressionType=\"String\" type=\"Binary\" order=\"ascending\"/>\n"
"    </fetchIndex>\n"
"  </entity>\n"
"  <entity name=\"Folder\" representedClassName=\"NSManagedObject\" syncable=\"YES\">\n"
"    <relationship name=\"notes\" optional=\"YES\" toMany=\"YES\" deletionRule=\"Nullify\" destinationEntity=\"Note\" inverseName=\"folder\" inverseEntity=\"Note\"/>\n"
"  </entity>\n"
"</model>\n";

/* (Elements are matched by their opening tag: Apple's NSXMLDocument
   writes an empty one as a pair, gnustep-base's closes it.)
   Fetch indexes are written back as Xcode writes them - between the
   properties and the constraints, the Indexed checkbox as the index it
   compiled to - and read back the same. */
- (void)testFetchIndexesRoundTrip
{
    NSManagedObjectModel *original = [self compileXML:kIndexedModelXML named:@"indexed"];
    NSError *error = nil;
    NSString *serialized = [CDModelSerializer contentsXMLForModel:original error:&error];

    XCTAssertNotNil(serialized, @"%@", error);
    XCTAssertTrue([serialized rangeOfString:@"<fetchIndex name=\"byFolderNewest\" partialIndexPredicate=\"stamp != nil\">"].location != NSNotFound, @"%@", serialized);
    XCTAssertTrue([serialized rangeOfString:@"<fetchIndexElement property=\"stamp\" type=\"Binary\" order=\"descending\""].location != NSNotFound);
    XCTAssertTrue([serialized rangeOfString:@"<fetchIndexElement property=\"lat\" type=\"RTree\""].location != NSNotFound);
    XCTAssertTrue([serialized rangeOfString:@"<fetchIndexElement expression=\"lowercase:(name)\" expressionType=\"String\" type=\"Binary\" order=\"ascending\""].location != NSNotFound, @"%@", serialized);
    XCTAssertTrue([serialized rangeOfString:@"<fetchIndex name=\"byLegacyIndex\">"].location != NSNotFound, @"the checkbox, as the index it became");
    XCTAssertTrue([serialized rangeOfString:@"indexed=\"YES\""].location == NSNotFound);

    NSManagedObjectModel *reparsed = [self compileXML:serialized named:@"reindexed"];
    NSEntityDescription *note = [[reparsed entitiesByName] objectForKey:@"Note"];

    XCTAssertEqualObjects([[note indexes] valueForKey:@"name"],
                          (@[ @"byName", @"byFolderNewest", @"byPlace", @"byLowerName", @"byLegacyIndex" ]));

    NSFetchIndexDescription *lower = [[note indexes] objectAtIndex:3];
    NSPropertyDescription *expression = [[[lower elements] firstObject] property];

    XCTAssertTrue([expression isKindOfClass:[NSExpressionDescription class]]);
    NSExpression *lowered = [(NSExpressionDescription *)expression expression];

    XCTAssertEqual([lowered expressionType], NSFunctionExpressionType);
    XCTAssertTrue([[lowered function] hasPrefix:@"lowercase"], @"%@", [lowered function]);
    XCTAssertEqualObjects([[[lowered arguments] firstObject] keyPath], @"name");
    XCTAssertEqual([(NSExpressionDescription *)expression expressionResultType], NSStringAttributeType);
    XCTAssertTrue([[[note attributesByName] objectForKey:@"legacy"] isIndexed]);

    /* And it stays put. */
    XCTAssertEqualObjects([CDModelSerializer contentsXMLForModel:reparsed error:&error], serialized);
}

/* Apple's momc refuses an R-tree element on anything but a small number. */
- (void)testAnRTreeOfTextIsRefused
{
    NSString *xml = [kIndexedModelXML stringByReplacingOccurrencesOfString:@"<fetchIndexElement property=\"lat\" type=\"RTree\"/>"
                                                                withString:@"<fetchIndexElement property=\"name\" type=\"RTree\"/>"];
    NSString *modelDir = [self.scratchDir stringByAppendingPathComponent:@"rtree.xcdatamodel"];
    NSError *error = nil;

    [[NSFileManager defaultManager] createDirectoryAtPath:modelDir withIntermediateDirectories:YES attributes:nil error:NULL];
    [xml writeToFile:[modelDir stringByAppendingPathComponent:@"contents"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    XCTAssertNil([CDModelCompiler compileModelAtPath:modelDir error:&error]);
    XCTAssertTrue([[error localizedDescription] rangeOfString:@"R-Tree elements only support"].location != NSNotFound, @"%@", error);
}

- (void)testPreserveAfterDeletionIsXcodesSpelling
{
    NSString *head = @"<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
        "<model type=\"com.apple.IDECoreDataModeler.DataModel\" documentVersion=\"1.0\" sourceLanguage=\"Objective-C\">\n"
        "  <entity name=\"Item\" representedClassName=\"NSManagedObject\" syncable=\"YES\">\n";
    NSString *tail = @"  </entity>\n</model>\n";
    NSDictionary *isRead = [NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithBool:YES], @"preserveAfterDeletion",
        [NSNumber numberWithBool:NO], @"preserveValueOnDeletion", nil];

    for (NSString *spelling in isRead) {
        NSString *xml = [NSString stringWithFormat:@"%@    <attribute name=\"key\" attributeType=\"String\" %@=\"YES\"/>\n"
                         "    <attribute name=\"other\" optional=\"YES\" attributeType=\"String\"/>\n%@", head, spelling, tail];
        NSManagedObjectModel *model = [self compileXML:xml named:spelling];
        NSDictionary *attributes = [[[model entitiesByName] objectForKey:@"Item"] attributesByName];
        BOOL read = [[isRead objectForKey:spelling] boolValue];

        XCTAssertEqual((BOOL)[[attributes objectForKey:@"key"] preservesValueInHistoryOnDeletion], read,
                       @"%@ %@ be read", spelling, read ? @"should" : @"should not");
        XCTAssertFalse([[attributes objectForKey:@"other"] preservesValueInHistoryOnDeletion]);

        /* And the flag is written back under the one name, or not at all. */
        NSString *written = [CDModelSerializer contentsXMLForModel:model error:NULL];
        XCTAssertNotNil(written);
        XCTAssertEqual((BOOL)([written rangeOfString:@"preserveAfterDeletion=\"YES\""].location != NSNotFound), read,
                       @"written as Xcode writes it: %@", written);
        XCTAssertTrue([written rangeOfString:@"preserveValueOnDeletion"].location == NSNotFound);
    }
}

/* A model's version identifier is written as the version's Identifier
   (userDefinedModelVersionIdentifier) and compiled back into the one
   version identifier; a model without one gets a blank Identifier and
   compiles back to none. */
- (void)testVersionIdentifierRoundTrips
{
    NSManagedObjectModel *original = [self compileXML:kRichModelXML named:@"unidentified"];
    XCTAssertEqual([[original versionIdentifiers] count], (NSUInteger)0);

    [original setVersionIdentifiers:[NSSet setWithObject:@"odata:0123456789abcdef"]];
    NSError *error = nil;
    NSString *serialized = [CDModelSerializer contentsXMLForModel:original error:&error];
    XCTAssertNotNil(serialized, @"serialize failed: %@", error);
    XCTAssertTrue([serialized rangeOfString:@"userDefinedModelVersionIdentifier=\"odata:0123456789abcdef\""].location != NSNotFound,
                  @"%@", serialized);

    NSManagedObjectModel *reparsed = [self compileXML:serialized named:@"identified"];
    XCTAssertEqualObjects([reparsed versionIdentifiers], [NSSet setWithObject:@"odata:0123456789abcdef"]);
}

/* serialize(compile(serialize(m))) == serialize(m): the output is
   deterministic and stable, so saving an unmodified document rewrites
   the identical file. */
- (void)testSerializationIsDeterministic
{
    NSManagedObjectModel *original = [self compileXML:kRichModelXML named:@"original"];

    NSError *error = nil;
    NSString *first = [CDModelSerializer contentsXMLForModel:original error:&error];
    XCTAssertNotNil(first, @"serialize failed: %@", error);

    NSManagedObjectModel *reparsed = [self compileXML:first named:@"reparsed"];
    NSString *second = [CDModelSerializer contentsXMLForModel:reparsed error:&error];
    XCTAssertNotNil(second, @"second serialize failed: %@", error);

    XCTAssertEqualObjects(first, second);
}

/* Layout geometry lands in the <elements> section and round-trips
   through a reparse of the written XML. */
- (void)testEntityLayoutsAreWritten
{
    NSManagedObjectModel *model = [self compileXML:kRichModelXML named:@"original"];
    NSDictionary *layouts = [NSDictionary dictionaryWithObject:
        [NSDictionary dictionaryWithObjectsAndKeys:
            @"10", @"positionX", @"-20", @"positionY",
            @"200", @"width", @"90", @"height", nil]
        forKey:@"Article"];

    NSError *error = nil;
    NSString *xml = [CDModelSerializer contentsXMLForModel:model
                                             entityLayouts:layouts
                                                     error:&error];
    XCTAssertNotNil(xml, @"serialize failed: %@", error);

    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithXMLString:xml options:0 error:&error];
    XCTAssertNotNil(doc, @"reparse failed: %@", error);
    NSArray *elements = [[doc rootElement] elementsForName:@"elements"];
    XCTAssertEqual([elements count], (NSUInteger)1);

    BOOL found = NO;
    for (NSXMLElement *element in [[elements objectAtIndex:0] elementsForName:@"element"]) {
        if (![[[element attributeForName:@"name"] stringValue] isEqualToString:@"Article"])
            continue;
        found = YES;
        XCTAssertEqualObjects([[element attributeForName:@"positionX"] stringValue], @"10");
        XCTAssertEqualObjects([[element attributeForName:@"positionY"] stringValue], @"-20");
        XCTAssertEqualObjects([[element attributeForName:@"width"] stringValue], @"200");
        XCTAssertEqualObjects([[element attributeForName:@"height"] stringValue], @"90");
    }
    XCTAssertTrue(found);
}

- (void)testSubentityListsOnlyItsOwnProperties
{
    /* -properties includes what an entity inherits (on Apple, and here);
       the model file lists only what it declares. */
    NSManagedObjectModel *original = [self compileXML:kRichModelXML named:@"original"];
    NSError *error = nil;
    NSString *serialized = [CDModelSerializer contentsXMLForModel:original error:&error];
    NSRange start = [serialized rangeOfString:@"<entity name=\"FeaturedArticle\""];
    XCTAssertTrue(start.location != NSNotFound);
    NSRange end = [serialized rangeOfString:@"</entity>" options:0 range:NSMakeRange(start.location, serialized.length - start.location)];
    NSString *featured = [serialized substringWithRange:NSMakeRange(start.location, NSMaxRange(end) - start.location)];
    XCTAssertTrue([featured containsString:@"name=\"badge\""], @"%@", featured);
    NSEntityDescription *article = [[original entitiesByName] objectForKey:@"Article"];
    for (NSString *inherited in [[article propertiesByName] allKeys]) {
        NSString *declaration = [NSString stringWithFormat:@"name=\"%@\"", inherited];
        XCTAssertFalse([featured containsString:declaration], @"%@ is Article's, not FeaturedArticle's: %@", inherited, featured);
    }
}

- (void)testAnEntityBeneathItselfIsRefused
{
    NSString *xml = @"<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
        @"<model type=\"com.apple.IDECoreDataModeler.DataModel\" documentVersion=\"1.0\">\n"
        @"  <entity name=\"A\" representedClassName=\"NSManagedObject\" parentEntity=\"B\"/>\n"
        @"  <entity name=\"B\" representedClassName=\"NSManagedObject\" parentEntity=\"A\"/>\n"
        @"</model>\n";
    NSError *error = nil;
    XCTAssertNil([CDModelCompiler compileModelContentsXML:xml error:&error]);
    XCTAssertTrue([[error localizedDescription] containsString:@"beneath itself"], @"%@", error);
}

/* Composite attributes as Xcode writes them: an attribute of type
   Composite naming a <composite> of the model, whose attributes are its
   elements, a composite among them.  They compile to
   NSCompositeAttributeDescription and serialize back under their names. */
static NSString *const kCompositeModelXML =
    @"<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
    @"<model type=\"com.apple.IDECoreDataModeler.DataModel\" documentVersion=\"1.0\">\n"
    @"  <entity name=\"Place\" representedClassName=\"NSManagedObject\">\n"
    @"    <attribute name=\"name\" optional=\"YES\" attributeType=\"String\"/>\n"
    @"    <attribute name=\"location\" optional=\"YES\" attributeType=\"Composite\" composite=\"Location\"/>\n"
    @"  </entity>\n"
    @"  <composite name=\"Location\">\n"
    @"    <attribute name=\"latitude\" optional=\"YES\" attributeType=\"Double\" defaultValueString=\"0.0\" usesScalarValueType=\"YES\"/>\n"
    @"    <attribute name=\"longitude\" optional=\"YES\" attributeType=\"Double\" defaultValueString=\"0.0\" usesScalarValueType=\"YES\"/>\n"
    @"    <attribute name=\"source\" optional=\"YES\" attributeType=\"Composite\" composite=\"Source\"/>\n"
    @"  </composite>\n"
    @"  <composite name=\"Source\">\n"
    @"    <attribute name=\"label\" optional=\"YES\" attributeType=\"String\"/>\n"
    @"  </composite>\n"
    @"</model>\n";

- (void)assertCompositeModel:(NSManagedObjectModel *)model
{
    NSCompositeAttributeDescription *location =
        [[[[model entitiesByName] objectForKey:@"Place"] attributesByName] objectForKey:@"location"];

    XCTAssertTrue([location isKindOfClass:[NSCompositeAttributeDescription class]], @"%@", location);
    XCTAssertEqual([location attributeType], (NSAttributeType)NSCompositeAttributeType);
    XCTAssertEqualObjects([[location elements] valueForKey:@"name"],
                          ([NSArray arrayWithObjects:@"latitude", @"longitude", @"source", nil]));
    XCTAssertEqual([[[location elements] objectAtIndex:0] attributeType], (NSAttributeType)NSDoubleAttributeType);
    XCTAssertEqualObjects([[[location elements] objectAtIndex:0] defaultValue], [NSNumber numberWithDouble:0]);

    NSCompositeAttributeDescription *source = [[location elements] lastObject];
    XCTAssertTrue([source isKindOfClass:[NSCompositeAttributeDescription class]]);
    XCTAssertEqualObjects([[source elements] valueForKey:@"name"], [NSArray arrayWithObject:@"label"]);
}

- (void)testCompositeAttributesCompileAndRoundTrip
{
    NSError *error = nil;
    NSManagedObjectModel *model = [CDModelCompiler compileModelContentsXML:kCompositeModelXML error:&error];
    XCTAssertNotNil(model, @"%@", error);
    [self assertCompositeModel:model];

    NSString *serialized = [CDModelSerializer contentsXMLForModel:model error:&error];
    XCTAssertNotNil(serialized, @"%@", error);
    XCTAssertTrue([serialized containsString:@"composite=\"Location\""], @"%@", serialized);
    XCTAssertTrue([serialized containsString:@"<composite name=\"Source\">"], @"%@", serialized);

    NSManagedObjectModel *reparsed = [CDModelCompiler compileModelContentsXML:serialized error:&error];
    XCTAssertNotNil(reparsed, @"%@", error);
    [self assertCompositeModel:reparsed];
    XCTAssertEqualObjects([reparsed entityVersionHashesByName], [model entityVersionHashesByName]);
    XCTAssertEqualObjects([CDModelSerializer contentsXMLForModel:reparsed error:&error], serialized);
}

/* A composite made in code has no name of its own: it is named after its
   attribute. */
- (void)testACompositeMadeInCodeIsNamedAfterItsAttribute
{
    NSAttributeDescription *latitude = [[NSAttributeDescription alloc] init];
    [latitude setName:@"latitude"];
    [latitude setAttributeType:NSDoubleAttributeType];
    NSCompositeAttributeDescription *location = [[NSCompositeAttributeDescription alloc] init];
    [location setName:@"location"];
    [location setElements:[NSArray arrayWithObject:latitude]];
    NSEntityDescription *place = [[NSEntityDescription alloc] init];
    [place setName:@"Place"];
    [place setProperties:[NSArray arrayWithObject:location]];
    NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
    [model setEntities:[NSArray arrayWithObject:place]];

    NSError *error = nil;
    NSString *serialized = [CDModelSerializer contentsXMLForModel:model error:&error];
    XCTAssertTrue([serialized containsString:@"composite=\"Location\""], @"%@ %@", serialized, error);
    XCTAssertTrue([serialized containsString:@"<composite name=\"Location\">"], @"%@", serialized);
}

/* kCompositeModelXML with Place's indexes. */
static NSString *compositeModelIndexedBy(NSString *elements)
{
    return [kCompositeModelXML stringByReplacingOccurrencesOfString:@"  </entity>\n"
        withString:[NSString stringWithFormat:@"    <fetchIndex name=\"byPoint\">\n%@    </fetchIndex>\n  </entity>\n", elements]];
}

/* As Apple's Core Data, which refuses a composite in an index. */
- (void)testACompositeIsNoIndexElement
{
    NSError *error = nil;

    XCTAssertNil([CDModelCompiler compileModelContentsXML:compositeModelIndexedBy(@"      <fetchIndexElement property=\"location\" type=\"Binary\" order=\"ascending\"/>\n")
                                                    error:&error]);
    XCTAssertTrue([[error localizedDescription] containsString:@"a composite attribute cannot be an index element"], @"%@", error);
}

/* FreeCoreData's own: an element of a composite, by its key path - a
   Double in an R-tree too.  The momc of macOS refuses it, there being no
   such element in Apple's Core Data. */
- (void)testAnElementOfACompositeIsIndexedByItsKeyPath
{
    NSString *xml = compositeModelIndexedBy(
        @"      <fetchIndexElement property=\"location.latitude\" type=\"RTree\"/>\n"
        @"      <fetchIndexElement property=\"location.longitude\" type=\"RTree\"/>\n");
    NSError *error = nil;
    NSManagedObjectModel *model = [CDModelCompiler compileModelContentsXML:xml error:&error];

#if GNUSTEP
    XCTAssertNotNil(model, @"%@", error);
    NSFetchIndexDescription *index = [[[[model entitiesByName] objectForKey:@"Place"] indexes] firstObject];
    XCTAssertEqualObjects([[index elements] valueForKey:@"propertyName"],
                          ([NSArray arrayWithObjects:@"location.latitude", @"location.longitude", nil]));
    XCTAssertEqual([[[index elements] firstObject] collationType], NSFetchIndexElementTypeRTree);

    NSString *serialized = [CDModelSerializer contentsXMLForModel:model error:&error];
    XCTAssertTrue([serialized containsString:@"<fetchIndexElement property=\"location.longitude\" type=\"RTree\""], @"%@", serialized);
    XCTAssertEqualObjects([CDModelSerializer contentsXMLForModel:[CDModelCompiler compileModelContentsXML:serialized error:&error] error:&error],
                          serialized);

    XCTAssertNil([CDModelCompiler compileModelContentsXML:compositeModelIndexedBy(@"      <fetchIndexElement property=\"location.source.label\" type=\"RTree\"/>\n")
                                                    error:&error]);
    XCTAssertTrue([[error localizedDescription] containsString:@"rtree indexes can only be created for numbers"], @"%@", error);
    XCTAssertNil([CDModelCompiler compileModelContentsXML:compositeModelIndexedBy(@"      <fetchIndexElement property=\"location.nowhere\" type=\"Binary\"/>\n")
                                                    error:&error]);
    XCTAssertTrue([[error localizedDescription] containsString:@"names no element"], @"%@", error);
#else
    XCTAssertNil(model);
    XCTAssertTrue([[error localizedDescription] containsString:@"only FreeCoreData"], @"%@", error);
#endif
}

- (void)testACompositeHoldingItselfIsRefused
{
    NSString *xml = @"<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
        @"<model type=\"com.apple.IDECoreDataModeler.DataModel\" documentVersion=\"1.0\">\n"
        @"  <entity name=\"A\" representedClassName=\"NSManagedObject\">\n"
        @"    <attribute name=\"c\" optional=\"YES\" attributeType=\"Composite\" composite=\"C\"/>\n"
        @"  </entity>\n"
        @"  <composite name=\"C\">\n"
        @"    <attribute name=\"again\" optional=\"YES\" attributeType=\"Composite\" composite=\"C\"/>\n"
        @"  </composite>\n"
        @"</model>\n";
    NSError *error = nil;
    XCTAssertNil([CDModelCompiler compileModelContentsXML:xml error:&error]);
    XCTAssertTrue([[error localizedDescription] containsString:@"contains itself"], @"%@", error);
}

@end
