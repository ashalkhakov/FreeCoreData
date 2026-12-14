/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */

#import "CDModelSerializer.h"
#import "CDModelCompiler.h"
#import <CoreData/CoreData.h>

NSString * const CDModelSerializerErrorDomain=@"CDModelSerializerErrorDomain";

static NSString * const CDModelSerializerException=@"CDModelSerializerException";

static void sfailf(NSString *format,...) __attribute__((noreturn));
static void sfailf(NSString *format,...){
   va_list arguments;
   va_start(arguments,format);
   NSString *message=[[NSString alloc] initWithFormat:format arguments:arguments];
   va_end(arguments);
   [NSException raise:CDModelSerializerException format:@"%@",message];
   abort(); /* not reached */
}

/* --- helpers -------------------------------------------------------- */

static void setAttr(NSXMLElement *element,NSString *name,NSString *value){
   if(value==nil)
    return;

   NSXMLNode *node=[NSXMLNode attributeWithName:name stringValue:value];

   [element addAttribute:node];
}

static NSString *attributeTypeName(NSAttributeType type,NSString *context){
   switch(type){
    case NSUndefinedAttributeType:     return @"Undefined";
    case NSInteger16AttributeType:     return @"Integer 16";
    case NSInteger32AttributeType:     return @"Integer 32";
    case NSInteger64AttributeType:     return @"Integer 64";
    case NSDecimalAttributeType:       return @"Decimal";
    case NSDoubleAttributeType:        return @"Double";
    case NSFloatAttributeType:         return @"Float";
    case NSStringAttributeType:        return @"String";
    case NSBooleanAttributeType:       return @"Boolean";
    case NSDateAttributeType:          return @"Date";
    case NSBinaryDataAttributeType:    return @"Binary";
    case NSTransformableAttributeType: return @"Transformable";
    case NSUUIDAttributeType:          return @"UUID";
    case NSURIAttributeType:           return @"URI";
    case NSCompositeAttributeType:     return @"Composite";
    default:
     sfailf(@"%@: attribute type %d has no Xcode spelling",context,(int)type);
   }
}

/* Xcode writes date defaults as defaultDateTimeInterval; everything
   else as defaultValueString. */
static void writeDefaultValue(NSXMLElement *element,NSAttributeDescription *attribute,NSString *context){
   id value=[attribute defaultValue];

   if(value==nil)
    return;

   switch([attribute attributeType]){
    case NSDateAttributeType:
     setAttr(element,@"defaultDateTimeInterval",
             [[NSNumber numberWithDouble:[value timeIntervalSinceReferenceDate]] stringValue]);
     return;
    case NSStringAttributeType:
     setAttr(element,@"defaultValueString",value);
     return;
    case NSBooleanAttributeType:
     setAttr(element,@"defaultValueString",[value boolValue]?@"YES":@"NO");
     return;
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
    case NSDoubleAttributeType:
    case NSFloatAttributeType:
    case NSDecimalAttributeType:
     setAttr(element,@"defaultValueString",[value stringValue]);
     return;
    case NSUUIDAttributeType:
     setAttr(element,@"defaultValueString",[value UUIDString]);
     return;
    case NSURIAttributeType:
     setAttr(element,@"defaultValueString",[value absoluteString]);
     return;
    default:
     sfailf(@"%@: cannot serialize a default value for this attribute type",context);
   }
}

/* Inverse of CDModelCompiler's derivationExpressionFromString: Xcode
   spelling - "now()", "function:(key.path)" (colon form even where
   gnustep-base stores the colon-less name), or a bare key path. */
static NSString *derivationString(NSExpression *expression,NSString *context){
   switch([expression expressionType]){

    case NSKeyPathExpressionType:
     return [expression keyPath];

    case NSFunctionExpressionType:{
     NSString *name=[expression function];

     if([name hasSuffix:@":"])
      name=[name substringToIndex:[name length]-1];

     NSArray *arguments=[expression arguments];

     if([arguments count]==0)
      return [name stringByAppendingString:@"()"];

     NSExpression *argument=[arguments objectAtIndex:0];
     NSString     *argumentString;

     if([argument expressionType]==NSKeyPathExpressionType)
      argumentString=[argument keyPath];
     else
      argumentString=[argument description];

     return [NSString stringWithFormat:@"%@:(%@)",name,argumentString];
    }

    default:
     sfailf(@"%@: cannot serialize derivation expression %@",context,expression);
   }
}

static NSString *deleteRuleName(NSDeleteRule rule){
   switch(rule){
    case NSCascadeDeleteRule:  return @"Cascade";
    case NSDenyDeleteRule:     return @"Deny";
    case NSNoActionDeleteRule: return @"No Action";
    case NSNullifyDeleteRule:
    default:                   return @"Nullify";
   }
}

static void writeUserInfo(NSXMLElement *element,NSDictionary *userInfo){
   if([userInfo count]==0)
    return;

   NSXMLElement *wrapper=[NSXMLElement elementWithName:@"userInfo"];

   for(NSString *key in [[userInfo allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    NSXMLElement *entry=[NSXMLElement elementWithName:@"entry"];

    setAttr(entry,@"key",key);
    setAttr(entry,@"value",[[userInfo objectForKey:key] description]);
    [wrapper addChild:entry];
   }
   [element addChild:wrapper];
}

static NSString *constraintMemberName(id member){
   if([member respondsToSelector:@selector(name)])
    return [member name];
   return [member description];
}

/* --- serialization -------------------------------------------------- */

static NSXMLElement *elementForAttribute(NSAttributeDescription *attribute,NSString *entityName,NSMutableDictionary *composites);

/* The <composite> elements of a model, by name, as its attributes are
   written.  A composite keeps the name it was compiled from; one made in
   code or read from a compiled model, which keep none, is named after its
   attribute, capitalized ("location" is "Location"), and numbered where
   two such would share a name. */
static NSString *nameOfComposite(NSCompositeAttributeDescription *attribute,NSString *context,NSMutableDictionary *composites){
   NSString *name=[CDModelCompiler compositeNameOfAttribute:attribute];

   if(name!=nil && [composites objectForKey:name]!=nil)
    return name;
   if(name==nil){
    NSString  *base=[[[attribute name] substringToIndex:1] uppercaseString];
    NSUInteger suffix=1;

    base=[base stringByAppendingString:[[attribute name] substringFromIndex:1]];
    name=base;
    while([composites objectForKey:name]!=nil)
     name=[base stringByAppendingFormat:@"%lu",(unsigned long)suffix++];
   }

   NSXMLElement *element=[NSXMLElement elementWithName:@"composite"];

   setAttr(element,@"name",name);
   [composites setObject:element forKey:name];
   for(NSAttributeDescription *member in [attribute elements])
    [element addChild:elementForAttribute(member,name,composites)];
   return name;
}

static NSXMLElement *elementForAttribute(NSAttributeDescription *attribute,NSString *entityName,NSMutableDictionary *composites){
   NSString     *context=[NSString stringWithFormat:@"%@.%@",entityName,[attribute name]];
   NSXMLElement *element=[NSXMLElement elementWithName:@"attribute"];

   setAttr(element,@"name",[attribute name]);
   if([attribute isOptional])
    setAttr(element,@"optional",@"YES");

   if([attribute isKindOfClass:[NSDerivedAttributeDescription class]]){
    NSExpression *expression=[(NSDerivedAttributeDescription *)attribute derivationExpression];

    setAttr(element,@"derived",@"YES");
    if(expression!=nil)
     setAttr(element,@"derivationExpression",derivationString(expression,context));
   }

   setAttr(element,@"attributeType",
           attributeTypeName([attribute attributeType],context));
   if([attribute isKindOfClass:[NSCompositeAttributeDescription class]])
    setAttr(element,@"composite",nameOfComposite((NSCompositeAttributeDescription *)attribute,context,composites));
   if([attribute isTransient])
    setAttr(element,@"transient",@"YES");
   if([attribute preservesValueInHistoryOnDeletion])
    setAttr(element,@"preserveAfterDeletion",@"YES");
   if([attribute allowsExternalBinaryDataStorage])
    setAttr(element,@"allowsExternalBinaryDataStorage",@"YES");
   if([attribute versionHashModifier]!=nil)
    setAttr(element,@"versionHashModifier",[attribute versionHashModifier]);
   if([[attribute valueTransformerName] length]>0 &&
      [attribute attributeType]==NSTransformableAttributeType)
    setAttr(element,@"valueTransformerName",[attribute valueTransformerName]);
   if([[attribute attributeValueClassName] length]>0 &&
      [attribute attributeType]==NSTransformableAttributeType)
    setAttr(element,@"customClassName",[attribute attributeValueClassName]);
   writeDefaultValue(element,attribute,context);
   setAttr(element,@"usesScalarValueType",
           [CDModelCompiler attributeUsesScalarValueType:attribute]?@"YES":@"NO");

   /* Renaming identifier: Apple's getter falls back to the name, so
      only an explicitly different value is worth writing. */
   {
    NSString *renaming=[attribute renamingIdentifier];
    if(renaming!=nil && ![renaming isEqualToString:[attribute name]])
     setAttr(element,@"elementID",renaming);
   }

   /* Validation: re-emit the canonical predicate shapes in Xcode's
      spellings (lengths and numbers share min/maxValueString; dates
      use the interval attributes). */
   {
    NSDictionary *validation=[CDModelCompiler validationInfoForAttribute:attribute];

    if([validation objectForKey:@"min"]!=nil)
     setAttr(element,@"minValueString",[validation objectForKey:@"min"]);
    if([validation objectForKey:@"max"]!=nil)
     setAttr(element,@"maxValueString",[validation objectForKey:@"max"]);
    if([validation objectForKey:@"minLength"]!=nil)
     setAttr(element,@"minValueString",[validation objectForKey:@"minLength"]);
    if([validation objectForKey:@"maxLength"]!=nil)
     setAttr(element,@"maxValueString",[validation objectForKey:@"maxLength"]);
    if([validation objectForKey:@"regex"]!=nil)
     setAttr(element,@"regularExpressionString",[validation objectForKey:@"regex"]);
    if([validation objectForKey:@"minDate"]!=nil)
     setAttr(element,@"minDateTimeInterval",
             [[NSNumber numberWithDouble:
                 [[validation objectForKey:@"minDate"] timeIntervalSinceReferenceDate]] stringValue]);
    if([validation objectForKey:@"maxDate"]!=nil)
     setAttr(element,@"maxDateTimeInterval",
             [[NSNumber numberWithDouble:
                 [[validation objectForKey:@"maxDate"] timeIntervalSinceReferenceDate]] stringValue]);
   }
   writeUserInfo(element,[attribute userInfo]);
   return element;
}

static NSXMLElement *elementForRelationship(NSRelationshipDescription *relationship,NSString *entityName){
   NSXMLElement *element=[NSXMLElement elementWithName:@"relationship"];

   setAttr(element,@"name",[relationship name]);
   if([relationship isOptional])
    setAttr(element,@"optional",@"YES");
   if([relationship isTransient])
    setAttr(element,@"transient",@"YES");
   if([relationship versionHashModifier]!=nil)
    setAttr(element,@"versionHashModifier",[relationship versionHashModifier]);
   {
    NSString *renaming=[relationship renamingIdentifier];
    if(renaming!=nil && ![renaming isEqualToString:[relationship name]])
     setAttr(element,@"elementID",renaming);
   }

   if([relationship isToMany]){
    setAttr(element,@"toMany",@"YES");
    if([relationship minCount]>0)
     setAttr(element,@"minCount",
             [NSString stringWithFormat:@"%ld",(long)[relationship minCount]]);
    if([relationship maxCount]>0)
     setAttr(element,@"maxCount",
             [NSString stringWithFormat:@"%ld",(long)[relationship maxCount]]);
    if([relationship isOrdered])
     setAttr(element,@"ordered",@"YES");
   }
   else
    setAttr(element,@"maxCount",@"1");

   setAttr(element,@"deletionRule",deleteRuleName([relationship deleteRule]));
   if([relationship destinationEntity]!=nil)
    setAttr(element,@"destinationEntity",[[relationship destinationEntity] name]);

   NSRelationshipDescription *inverse=[relationship inverseRelationship];

   if(inverse!=nil){
    setAttr(element,@"inverseName",[inverse name]);
    setAttr(element,@"inverseEntity",
            [[inverse entity] name]?:[[relationship destinationEntity] name]);
   }
   writeUserInfo(element,[relationship userInfo]);
   return element;
}

static NSXMLElement *elementForEntity(NSEntityDescription *entity,NSMutableDictionary *composites){
   NSXMLElement *element=[NSXMLElement elementWithName:@"entity"];

   setAttr(element,@"name",[entity name]);
   setAttr(element,@"representedClassName",[entity managedObjectClassName]?:@"NSManagedObject");
   if([entity superentity]!=nil)
    setAttr(element,@"parentEntity",[[entity superentity] name]);
   if([entity isAbstract])
    setAttr(element,@"isAbstract",@"YES");
   if([entity versionHashModifier]!=nil)
    setAttr(element,@"versionHashModifier",[entity versionHashModifier]);
   {
    NSString *renaming=[entity renamingIdentifier];
    if(renaming!=nil && ![renaming isEqualToString:[entity name]])
     setAttr(element,@"elementID",renaming);
   }
   {
    NSString *codegen=[CDModelCompiler entityCodeGenerationType:entity];
    if(codegen!=nil)
     setAttr(element,@"codeGenerationType",codegen);
   }
   setAttr(element,@"syncable",@"YES");

   NSDictionary *attributes=[entity attributesByName];
   NSDictionary *relationships=[entity relationshipsByName];
   NSArray      *declared=[CDModelCompiler declaredPropertiesOfEntity:entity];
   NSDictionary *ownProperties=[NSDictionary dictionaryWithObjects:declared
                                                           forKeys:[declared valueForKey:@"name"]];

   /* propertiesByName includes inherited properties; the XML lists only
      the entity's own.  Sorted for deterministic output. */
   for(NSString *name in [[attributes allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    if([ownProperties objectForKey:name]==nil)
     continue;
    [element addChild:elementForAttribute([attributes objectForKey:name],[entity name],composites)];
   }
   for(NSString *name in [[relationships allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    if([ownProperties objectForKey:name]==nil)
     continue;
    [element addChild:elementForRelationship([relationships objectForKey:name],[entity name])];
   }

   /* Fetch indexes, between the properties and the constraints, as Xcode
      writes them.  An index the runtime made of an indexed attribute when
      it read an archive is one of them too. */
   for(NSFetchIndexDescription *index in [entity indexes]){
    NSXMLElement *indexElement=[NSXMLElement elementWithName:@"fetchIndex"];

    setAttr(indexElement,@"name",[index name]);
    if([index partialIndexPredicate]!=nil)
     setAttr(indexElement,@"partialIndexPredicate",[[index partialIndexPredicate] predicateFormat]);

    for(NSFetchIndexElementDescription *indexed in [index elements]){
     NSXMLElement          *item=[NSXMLElement elementWithName:@"fetchIndexElement"];
     NSPropertyDescription *property=[indexed property];

     if([property isKindOfClass:[NSExpressionDescription class]]){
      NSExpression *expression=[(NSExpressionDescription *)property expression];
      NSUInteger    type=[expression expressionType];

      /* In Xcode's spelling where the derivation writer has it (gnustep-base
         prints a function's arguments in a second pair of parentheses). */
      setAttr(item,@"expression",(type==NSKeyPathExpressionType || type==NSFunctionExpressionType)
          ?derivationString(expression,[entity name]):[expression description]);
      setAttr(item,@"expressionType",[CDModelCompiler nameForAttributeType:[(NSExpressionDescription *)property expressionResultType]]);
     }
     else
      setAttr(item,@"property",[indexed propertyName]);
     setAttr(item,@"type",([indexed collationType]==NSFetchIndexElementTypeRTree)?@"RTree":@"Binary");
     if([indexed collationType]!=NSFetchIndexElementTypeRTree)
      setAttr(item,@"order",[indexed isAscending]?@"ascending":@"descending");
     [indexElement addChild:item];
    }
    [element addChild:indexElement];
   }

   NSArray *constraints=[entity uniquenessConstraints];

   if([constraints count]>0){
    NSXMLElement *wrapper=[NSXMLElement elementWithName:@"uniquenessConstraints"];

    for(NSArray *constraint in constraints){
     NSXMLElement *constraintElement=[NSXMLElement elementWithName:@"uniquenessConstraint"];

     for(id member in constraint){
      NSXMLElement *item=[NSXMLElement elementWithName:@"constraint"];

      setAttr(item,@"value",constraintMemberName(member));
      [constraintElement addChild:item];
     }
     [wrapper addChild:constraintElement];
    }
    [element addChild:wrapper];
   }

   writeUserInfo(element,[entity userInfo]);
   return element;
}

static NSString *serializeModel(NSManagedObjectModel *model,NSDictionary *entityLayouts,NSDictionary *compositeElements){
   NSXMLElement *root=[NSXMLElement elementWithName:@"model"];

   setAttr(root,@"type",@"com.apple.IDECoreDataModeler.DataModel");
   setAttr(root,@"documentVersion",@"1.0");
   setAttr(root,@"lastSavedToolsVersion",@"1");
   setAttr(root,@"systemVersion",@"11.0");
   setAttr(root,@"minimumToolsVersion",@"Automatic");
   setAttr(root,@"sourceLanguage",@"Objective-C");
   /* An .xcdatamodel holds one identifier; with several, the first by
      name, so the output stays deterministic. */
   NSArray *versionIdentifiers=[[[model versionIdentifiers] allObjects]
       sortedArrayUsingSelector:@selector(compare:)];
   id versionIdentifier=[versionIdentifiers count]>0?[versionIdentifiers objectAtIndex:0]:@"";

   setAttr(root,@"userDefinedModelVersionIdentifier",
       [versionIdentifier isKindOfClass:[NSString class]]?versionIdentifier:[versionIdentifier description]);

   NSArray *entities=[[model entities] sortedArrayUsingComparator:
       ^NSComparisonResult(NSEntityDescription *a,NSEntityDescription *b){
        return [[a name] compare:[b name]];
       }];

   NSMutableDictionary *composites=[NSMutableDictionary dictionary];

   /* The composites given, used or not, are written as they are; an
      attribute made from one of them names it. */
   for(NSString *name in [[compositeElements allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    if([composites objectForKey:name]!=nil)
     continue;

    NSXMLElement *element=[NSXMLElement elementWithName:@"composite"];

    setAttr(element,@"name",name);
    [composites setObject:element forKey:name];
    for(NSAttributeDescription *member in [compositeElements objectForKey:name])
     [element addChild:elementForAttribute(member,name,composites)];
   }

   for(NSEntityDescription *entity in entities)
    [root addChild:elementForEntity(entity,composites)];
   /* After the entities, where Xcode writes them. */
   for(NSString *name in [[composites allKeys] sortedArrayUsingSelector:@selector(compare:)])
    [root addChild:[composites objectForKey:name]];

   for(NSString *configuration in [[model configurations]
           sortedArrayUsingSelector:@selector(compare:)]){
    NSXMLElement *element=[NSXMLElement elementWithName:@"configuration"];

    setAttr(element,@"name",configuration);

    NSArray *members=[[model entitiesForConfiguration:configuration]
        sortedArrayUsingComparator:
        ^NSComparisonResult(NSEntityDescription *a,NSEntityDescription *b){
         return [[a name] compare:[b name]];
        }];

    for(NSEntityDescription *member in members){
     NSXMLElement *memberElement=[NSXMLElement elementWithName:@"memberEntity"];

     setAttr(memberElement,@"name",[member name]);
     [element addChild:memberElement];
    }
    [root addChild:element];
   }

   NSDictionary *templates=[model fetchRequestTemplatesByName];

   for(NSString *name in [[templates allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    NSFetchRequest *request=[templates objectForKey:name];
    NSXMLElement   *element=[NSXMLElement elementWithName:@"fetchRequest"];

    setAttr(element,@"name",name);
    setAttr(element,@"entity",[[request entity] name]);
    if([request predicate]!=nil)
     setAttr(element,@"predicateString",[[request predicate] predicateFormat]);
    if([request fetchLimit]>0)
     setAttr(element,@"fetchLimit",
             [NSString stringWithFormat:@"%lu",(unsigned long)[request fetchLimit]]);
    if([request fetchBatchSize]>0)
     setAttr(element,@"fetchBatchSize",
             [NSString stringWithFormat:@"%lu",(unsigned long)[request fetchBatchSize]]);
    /* Xcode's integer spelling: 0 objects, 1 object IDs, 2 dictionaries. */
    if([request resultType]==NSManagedObjectIDResultType)
     setAttr(element,@"resultType",@"1");
    else if([request resultType]==NSDictionaryResultType)
     setAttr(element,@"resultType",@"2");
    /* Template flags, each written as it is: one left out would compile
       as NSFetchRequest's default, which is YES for all but the last.
       Xcode's spellings are inconsistent; these match its files. */
    setAttr(element,@"includeSubentities",[request includesSubentities]?@"YES":@"NO");
    setAttr(element,@"includePropertyValues",[request includesPropertyValues]?@"YES":@"NO");
    setAttr(element,@"returnObjectsAsFaults",[request returnsObjectsAsFaults]?@"YES":@"NO");
    setAttr(element,@"includesPendingChanges",[request includesPendingChanges]?@"YES":@"NO");
    if([request returnsDistinctResults])
     setAttr(element,@"returnDistinctResults",@"YES");
    [root addChild:element];
   }

   NSXMLElement *elements=[NSXMLElement elementWithName:@"elements"];

   for(NSEntityDescription *entity in entities){
    NSXMLElement *element=[NSXMLElement elementWithName:@"element"];
    NSDictionary *layout=[entityLayouts objectForKey:[entity name]];

    setAttr(element,@"name",[entity name]);
    setAttr(element,@"positionX",[layout objectForKey:@"positionX"]?:@"0");
    setAttr(element,@"positionY",[layout objectForKey:@"positionY"]?:@"0");
    setAttr(element,@"width",[layout objectForKey:@"width"]?:@"128");
    setAttr(element,@"height",[layout objectForKey:@"height"]?:@"128");
    [elements addChild:element];
   }
   [root addChild:elements];

   NSXMLDocument *document=[[NSXMLDocument alloc] initWithRootElement:root];

   [document setVersion:@"1.0"];
   [document setCharacterEncoding:@"UTF-8"];
   [document setStandalone:YES];
   return [document XMLStringWithOptions:NSXMLNodePrettyPrint];
}

/* --- public API ------------------------------------------------------ */

@implementation CDModelSerializer

+ (NSString *)contentsXMLForModel:(NSManagedObjectModel *)model
                    entityLayouts:(NSDictionary *)entityLayouts
                            error:(NSError **)error {
   return [self contentsXMLForModel:model entityLayouts:entityLayouts composites:nil error:error];
}

+ (NSString *)contentsXMLForModel:(NSManagedObjectModel *)model
                    entityLayouts:(NSDictionary *)entityLayouts
                       composites:(NSDictionary *)composites
                            error:(NSError **)error {
   @try {
    return serializeModel(model,entityLayouts,composites);
   }
   @catch(NSException *exception) {
    if(![[exception name] isEqualToString:CDModelSerializerException])
     @throw;
    if(error!=NULL)
     *error=[NSError errorWithDomain:CDModelSerializerErrorDomain
                                code:1
                            userInfo:[NSDictionary dictionaryWithObject:[exception reason]
                                                                 forKey:NSLocalizedDescriptionKey]];
    return nil;
   }
}

+ (NSString *)contentsXMLForModel:(NSManagedObjectModel *)model
                            error:(NSError **)error {
   return [self contentsXMLForModel:model entityLayouts:nil error:error];
}

/* --- decompilation --------------------------------------------------- */

static NSManagedObjectModel *unarchivedModel(NSString *momPath){
   /* Force +initialize on the classes that register Apple-compatible
      archive aliases (NSKeyPathExpression, ...) before unarchiving. */
   [NSPredicate class];
   [NSExpression class];

   NSData *data=[NSData dataWithContentsOfFile:momPath];

   if(data==nil)
    sfailf(@"cannot read %@",momPath);

   NSKeyedUnarchiver *unarchiver=[[NSKeyedUnarchiver alloc] initForReadingWithData:data];
   NSManagedObjectModel *model=[unarchiver decodeObjectForKey:@"root"];

   if(model==nil)
    sfailf(@"%@ does not contain an archived model",momPath);
   return model;
}

static void writeVersionDirectory(NSManagedObjectModel *model,NSString *versionDir){
   NSError *fsError=nil;

   if(![[NSFileManager defaultManager] createDirectoryAtPath:versionDir
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:&fsError])
    sfailf(@"cannot create %@: %@",versionDir,[fsError localizedDescription]);

   NSString *xml=serializeModel(model,nil,nil);

   if(![xml writeToFile:[versionDir stringByAppendingPathComponent:@"contents"]
             atomically:YES
               encoding:NSUTF8StringEncoding
                  error:&fsError])
    sfailf(@"cannot write %@/contents: %@",versionDir,[fsError localizedDescription]);
}

static void decompileArtifact(NSString *artifactPath,NSString *destinationPath){
   NSFileManager *fileManager=[NSFileManager defaultManager];

   if([[artifactPath pathExtension] isEqualToString:@"mom"]){
    writeVersionDirectory(unarchivedModel(artifactPath),destinationPath);
    return;
   }

   if(![[artifactPath pathExtension] isEqualToString:@"momd"])
    sfailf(@"%@ is not a .momd or .mom",artifactPath);

   NSMutableArray *versions=[NSMutableArray array];

   for(NSString *name in [[fileManager contentsOfDirectoryAtPath:artifactPath error:NULL]
                             sortedArrayUsingSelector:@selector(compare:)])
    if([[name pathExtension] isEqualToString:@"mom"])
     [versions addObject:name];

   if([versions count]==0)
    sfailf(@"%@ contains no .mom versions",artifactPath);

   NSError *fsError=nil;

   if([fileManager fileExistsAtPath:destinationPath])
    [fileManager removeItemAtPath:destinationPath error:NULL];
   if(![fileManager createDirectoryAtPath:destinationPath
              withIntermediateDirectories:YES
                               attributes:nil
                                    error:&fsError])
    sfailf(@"cannot create %@: %@",destinationPath,[fsError localizedDescription]);

   for(NSString *name in versions){
    NSString *baseName=[name stringByDeletingPathExtension];

    writeVersionDirectory(
        unarchivedModel([artifactPath stringByAppendingPathComponent:name]),
        [destinationPath stringByAppendingPathComponent:
            [baseName stringByAppendingPathExtension:@"xcdatamodel"]]);
   }

   NSString *current=[[versions objectAtIndex:0] stringByDeletingPathExtension];
   NSDictionary *versionInfo=[NSDictionary dictionaryWithContentsOfFile:
       [artifactPath stringByAppendingPathComponent:@"VersionInfo.plist"]];

   if([versionInfo objectForKey:@"NSManagedObjectModel_CurrentVersionName"]!=nil)
    current=[versionInfo objectForKey:@"NSManagedObjectModel_CurrentVersionName"];

   NSDictionary *plist=[NSDictionary dictionaryWithObject:
       [current stringByAppendingPathExtension:@"xcdatamodel"]
                                                   forKey:@"_XCCurrentVersionName"];
   NSData *plistData=[NSPropertyListSerialization dataWithPropertyList:plist
                                                                format:NSPropertyListXMLFormat_v1_0
                                                               options:0
                                                                 error:NULL];

   if(plistData==nil ||
      ![plistData writeToFile:[destinationPath stringByAppendingPathComponent:@".xccurrentversion"]
                   atomically:YES])
    sfailf(@"cannot write .xccurrentversion into %@",destinationPath);
}

+ (BOOL)decompileModelArtifactAtPath:(NSString *)artifactPath
                              toPath:(NSString *)destinationPath
                               error:(NSError **)error {
   @try {
    decompileArtifact(artifactPath,destinationPath);
    return YES;
   }
   @catch(NSException *exception) {
    if(![[exception name] isEqualToString:CDModelSerializerException])
     @throw;
    if(error!=NULL)
     *error=[NSError errorWithDomain:CDModelSerializerErrorDomain
                                code:1
                            userInfo:[NSDictionary dictionaryWithObject:[exception reason]
                                                                 forKey:NSLocalizedDescriptionKey]];
    return NO;
   }
}

@end
