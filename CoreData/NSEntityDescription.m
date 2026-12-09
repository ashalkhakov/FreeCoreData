/* Copyright (c) 2008 Dan Knapp
   Portions Copyright (c) Christopher J. W. Lloyd / Cocotron Project (https://github.com/cjwl/cocotron)

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import "NSEntityDescription-Private.h"
#import "NSFetchIndexDescription-Private.h"
#import <CoreData/NSManagedObjectContext.h>
#import <CoreData/NSManagedObjectModel.h>
#import <CoreData/NSPersistentStoreCoordinator.h>
#import <CoreData/NSPropertyDescription.h>
#import <CoreData/NSAttributeDescription.h>
#import <CoreData/NSRelationshipDescription.h>
#import <CoreData/NSManagedObject.h>
#import <Foundation/Foundation.h>
#import "CoreDataUtilities.h"
#import "CoreDataVersioning-Private.h"
#import <objc/runtime.h>
#import "CDRowValues.h"
#include <dispatch/dispatch.h>

/* NSPropertyDescription.m: the indexed flag of a property not yet in an
   entity (or just decoded), handed over once. */
@interface NSPropertyDescription (FetchIndexes)
- (BOOL) _takeIndexedFlag;
@end
#import <ctype.h>
#import <string.h>
#import <stdint.h>


@interface NSPropertyDescription(CoreDataPrivate)
- (void)_setEntity:(NSEntityDescription *)entity;
@end

/* NSManagedObjectModel.m: keeps the model's by-name table in step. */
@interface NSManagedObjectModel (EntityRenaming)
-(void)_entity:(NSEntityDescription *)entity didChangeNameFrom:(NSString *)oldName;
@end

/* NSManagedObject.m: what a wrapped custom relationship setter runs. */
@interface NSManagedObject (CustomRelationshipSetters)
-(void)_setValue:value forRelationshipNamed:(NSString *)name withSetter:(IMP)setter selector:(SEL)selector;
@end

@implementation NSEntityDescription

static id getValue(id self, SEL selector) {
    NSPropertyDescription *property = [[self entity] _propertyForSelector: selector];
    id result= [self valueForKey:[property name]];
   return result;
}


static void setValue(id self, SEL selector, id newValue) {
    NSPropertyDescription *property = [[self entity] _propertyForSelector: selector];
    [self setValue: newValue forKey:[property name]];
}

/* Scalar-typed accessors.  A @dynamic property declared with a scalar
   type ("@property (nonatomic) float depthHack;") must be backed by an
   IMP whose ABI matches that declaration: the object-typed getValue
   above returns an NSNumber pointer in the integer return register,
   while the caller of a float property reads the FP return register -
   so scalar reads through dot syntax returned garbage (and writes
   corrupted, boxing the bit pattern of a float as a pointer).  KVC was
   unaffected, which masked the bug (reported by UDQuakeTools).  One
   getter/setter pair per scalar encoding, boxing through KVC like the
   object versions. */
#define CD_SCALAR_ACCESSORS(SUFFIX,TYPE,BOX,UNBOX) \
static TYPE getValue_##SUFFIX(id self,SEL selector) { \
    NSPropertyDescription *property=[[self entity] _propertyForSelector:selector]; \
    return [[self valueForKey:[property name]] UNBOX]; \
} \
static void setValue_##SUFFIX(id self,SEL selector,TYPE newValue) { \
    NSPropertyDescription *property=[[self entity] _propertyForSelector:selector]; \
    [self setValue:[NSNumber BOX:newValue] forKey:[property name]]; \
}

CD_SCALAR_ACCESSORS(char,signed char,numberWithChar,charValue)
CD_SCALAR_ACCESSORS(uchar,unsigned char,numberWithUnsignedChar,unsignedCharValue)
CD_SCALAR_ACCESSORS(bool,bool,numberWithBool,boolValue)
CD_SCALAR_ACCESSORS(short,short,numberWithShort,shortValue)
CD_SCALAR_ACCESSORS(ushort,unsigned short,numberWithUnsignedShort,unsignedShortValue)
CD_SCALAR_ACCESSORS(int,int,numberWithInt,intValue)
CD_SCALAR_ACCESSORS(uint,unsigned int,numberWithUnsignedInt,unsignedIntValue)
CD_SCALAR_ACCESSORS(long,long,numberWithLong,longValue)
CD_SCALAR_ACCESSORS(ulong,unsigned long,numberWithUnsignedLong,unsignedLongValue)
CD_SCALAR_ACCESSORS(longlong,long long,numberWithLongLong,longLongValue)
CD_SCALAR_ACCESSORS(ulonglong,unsigned long long,numberWithUnsignedLongLong,unsignedLongLongValue)
CD_SCALAR_ACCESSORS(float,float,numberWithFloat,floatValue)
CD_SCALAR_ACCESSORS(double,double,numberWithDouble,doubleValue)

#undef CD_SCALAR_ACCESSORS

/* Getter/setter IMP pair for one scalar type encoding character, or
   NULL IMPs when the encoding is not a supported scalar. */
static void scalarAccessorsForEncoding(char encoding,IMP *getterp,IMP *setterp){
    switch(encoding){
        case 'c': *getterp=(IMP)getValue_char;     *setterp=(IMP)setValue_char;     return;
        case 'C': *getterp=(IMP)getValue_uchar;    *setterp=(IMP)setValue_uchar;    return;
        case 'B': *getterp=(IMP)getValue_bool;     *setterp=(IMP)setValue_bool;     return;
        case 's': *getterp=(IMP)getValue_short;    *setterp=(IMP)setValue_short;    return;
        case 'S': *getterp=(IMP)getValue_ushort;   *setterp=(IMP)setValue_ushort;   return;
        case 'i': *getterp=(IMP)getValue_int;      *setterp=(IMP)setValue_int;      return;
        case 'I': *getterp=(IMP)getValue_uint;     *setterp=(IMP)setValue_uint;     return;
        case 'l': *getterp=(IMP)getValue_long;     *setterp=(IMP)setValue_long;     return;
        case 'L': *getterp=(IMP)getValue_ulong;    *setterp=(IMP)setValue_ulong;    return;
        case 'q': *getterp=(IMP)getValue_longlong; *setterp=(IMP)setValue_longlong; return;
        case 'Q': *getterp=(IMP)getValue_ulonglong;*setterp=(IMP)setValue_ulonglong;return;
        case 'f': *getterp=(IMP)getValue_float;    *setterp=(IMP)setValue_float;    return;
        case 'd': *getterp=(IMP)getValue_double;   *setterp=(IMP)setValue_double;   return;
        default:  *getterp=NULL;                   *setterp=NULL;                   return;
    }
}

/* First character of the declared @property type on the target class
   (from the runtime's "T<encoding>,..." attribute string), or 0 when
   the class declares no such property. */
static char declaredPropertyTypeEncoding(Class class,NSString *propertyName){
    objc_property_t property=class_getProperty(class,[propertyName UTF8String]);

    if(property==NULL)
        return 0;

    const char *attributes=property_getAttributes(property);

    if(attributes==NULL || attributes[0]!='T')
        return 0;
    return attributes[1];
}

static void addObject(id self,SEL selector, id value){
   NSPropertyDescription *property=[[self entity] _propertyForSelector:selector];
   NSMutableSet *set=[self mutableSetValueForKey:[property name]];

   [set addObject:value];
}

static void removeObject(id self,SEL selector, id value){
   NSPropertyDescription *property=[[self entity] _propertyForSelector:selector];
   NSMutableSet *set=[self mutableSetValueForKey:[property name]];
   [set removeObject:value];
}

static void addObjectSet(id self,SEL selector,NSSet *values){
   NSPropertyDescription *property=[[self entity] _propertyForSelector:selector];
   NSMutableSet *set=[self mutableSetValueForKey:[property name]];
   [set unionSet:values];
}

static void removeObjectSet(id self,SEL selector,NSSet *values){
   NSPropertyDescription *property=[[self entity] _propertyForSelector:selector];
   NSMutableSet *set=[self mutableSetValueForKey:[property name]];
   [set minusSet:values];
}

BOOL _NSManagedObjectIMPIsGeneratedAccessor(IMP imp) {
   if(imp==(IMP)getValue || imp==(IMP)setValue || imp==(IMP)addObject ||
      imp==(IMP)removeObject || imp==(IMP)addObjectSet || imp==(IMP)removeObjectSet)
    return YES;

   /* The scalar accessors read through -valueForKey:; failing to
      recognize them here would make that read recurse forever. */
   static const char scalarEncodings[]="cCBsSiIlLqQfd";

   for(const char *encoding=scalarEncodings;*encoding!=0;encoding++){
    IMP getter=NULL,setter=NULL;

    scalarAccessorsForEncoding(*encoding,&getter,&setter);
    if(imp==getter || imp==setter)
     return YES;
   }
   return NO;
}

/* The entities' selector maps (_selectorPropertyMap): filled when a model
   is attached, then added to as accessors are called -- from every thread
   whose context reads an entity's objects, all sharing one model. A
   dictionary read while another thread adds to it can walk a bucket being
   rehashed, and two adding at once corrupt it.

   Every accessor call reads the map, and a selector is added once, the
   first time it is seen; so a map, once published, is never changed. An
   addition copies it, adds, and publishes the copy, under this lock, which
   orders the writers only: a reader loads the map and reads it without
   one. The map a copy replaces is not released, as a reader on another
   thread may still be in it; there are as many as selectors first seen. */
static NSLock *SelectorMapLock(void){
   static NSLock *lock=nil;
   static dispatch_once_t once;

   dispatch_once(&once,^{
    lock=[[NSLock alloc] init];
   });
   return lock;
}

/* A selector map loaded with what its publisher wrote into it seen, and
   published once filled (the atomics take no object pointers). */
static NSDictionary *loadSelectorMap(NSDictionary **slot){
   return (NSDictionary *)__atomic_load_n((void **)slot,__ATOMIC_ACQUIRE);
}

static void publishSelectorMap(NSDictionary **slot,NSDictionary *map){
   __atomic_store_n((void **)slot,(void *)map,__ATOMIC_RELEASE);
}

id keyObjectForSelector(SEL selector){
   return [NSNumber numberWithInteger: (NSInteger) selector];
}


static void appendMethodToList(Class class,NSString *selectorName,IMP imp,const char *types,SEL *selectorp){
    
    SEL selector=NSSelectorFromString(selectorName);
    
    class_addMethod(class, selector, imp, types);
    
    *selectorp=selector;
}

/* A new entity has empty collections, not missing ones: that is what
   Apple answers, and what code building a model in memory counts on --
   `entity.properties = [entity.properties arrayByAddingObject:p]` on a
   fresh entity added nothing when -properties was nil. */
-init {
   if((self=[super init])!=nil){
    _properties=[[NSMutableArray alloc] init];
    _propertiesByName=[[NSMutableDictionary alloc] init];
    _subentities=[[NSMutableDictionary alloc] init];
   }
   return self;
}

-initWithCoder:(NSCoder *)coder {
    if(![coder allowsKeyedCoding]) {
        [NSException raise: NSInvalidArgumentException format: @"%@ can not initWithCoder:%@", [self class], [coder class]];
        return nil;
    }
    
    _className = [[coder decodeObjectForKey: @"NSClassNameForEntity"] retain];
    _name = [[coder decodeObjectForKey: @"NSEntityName"] retain];
    _model = [coder decodeObjectForKey: @"NSManagedObjectModel"];
    /* NSProperties is a name->property dictionary, matching Apple's
       mom archives.  The port adds GSPropertyOrder (property names)
       so its own archive round trips keep -properties stable;
       archives without it (older port moms) fall back to name order
       - which is what Xcode's alphabetized model XML compiles to
       anyway.  (Apple's -properties order is unspecified, so the
       side key is a port nicety, not a compatibility need.) */
    {
     id decodedProperties = [coder decodeObjectForKey: @"NSProperties"];
     NSArray *order = [coder decodeObjectForKey: @"GSPropertyOrder"];

     _properties = [[NSMutableArray alloc] init];
     if([decodedProperties isKindOfClass: [NSDictionary class]]) {
        _propertiesByName = [decodedProperties mutableCopy];
        if(order == nil)
            order = [[decodedProperties allKeys]
                sortedArrayUsingSelector: @selector(compare:)];
        for(NSString *propertyName in order) {
            id property = [decodedProperties objectForKey: propertyName];
            if(property != nil)
                [_properties addObject: property];
        }
     }
     else {
        /* tolerate an array encoding: the array is its own order */
        _propertiesByName = [[NSMutableDictionary alloc] init];
        for(NSPropertyDescription *property in decodedProperties) {
            [_properties addObject: property];
            [_propertiesByName setObject: property forKey: [property name]];
        }
     }
    }
    _subentities = [[coder decodeObjectForKey: @"NSSubentities"] retain];
    _superentity = [[coder decodeObjectForKey: @"NSSuperentity"] retain];
    _userInfo = [[coder decodeObjectForKey: @"NSUserInfo"] retain];
    _versionHashModifier= [[coder decodeObjectForKey: @"NSVersionHashModifier"] retain];
    _renamingIdentifier= [[coder decodeObjectForKey: @"NSRenamingIdentifier"] retain];
    _uniquenessConstraints = [[coder decodeObjectForKey: @"NSUniquenessConstraints"] retain];
    _compoundIndexes = [[coder decodeObjectForKey: @"NSCompoundIndexes"] retain];
    /* Apple makes an index of every attribute archived as indexed, named
       after it, ahead of the archived indexes - which is how a compiled
       model comes to have a "title" index beside the "byTitle" its source
       declared.  One already archived under that name is not made twice,
       so a model survives being archived again unchanged. */
    {
     NSArray        *archived = [coder decodeObjectForKey: @"NSFetchIndexDescriptions"];
     NSSet          *names = [NSSet setWithArray: [archived valueForKey: @"name"]];
     NSMutableArray *indexes = [NSMutableArray array];

     for(NSPropertyDescription *property in _properties)
        if([property _takeIndexedFlag] && [property isKindOfClass: [NSAttributeDescription class]] &&
           ![names containsObject: [property name]])
            [indexes addObject: [self _singlePropertyIndexFor: property]];
     if(archived != nil)
        [indexes addObjectsFromArray: archived];
     [self setIndexes: indexes];
    }
    /* Apple's momc only writes the flag when the entity is abstract. */
    _isAbstract = [coder decodeBoolForKey: @"NSIsAbstract"];
    
    _selectorPropertyMap = [[NSMutableDictionary alloc] init];
    
    _hasBeenInstantiated = NO;
    
    [self _installPropertyAccessors];
    return self;
}

/* A relationship's custom setter usually only sets its primitive value,
   often as objects, and Core Data keeps the inverse in step all the same
   - whether the setter is called directly or by -setValue:forKey:.  So
   the class's setter is wrapped, once: the wrapper calls it, and the
   object then keeps the value by ID and tells the objects it left and
   joined (-_setValue:forRelationshipNamed:withSetter: in
   NSManagedObject.m).  The relationship is found by name when the setter
   runs, since one class may serve the entities of several models. */
static void wrapRelationshipSetter(Method setter,NSString *propertyName){
    static NSMutableSet *wrapped=nil;

    @synchronized([NSEntityDescription class]){
        if(wrapped==nil)
            wrapped=[[NSMutableSet alloc] init];

        NSValue *key=[NSValue valueWithPointer:setter];

        if([wrapped containsObject:key])
            return;
        [wrapped addObject:key];

        IMP       original=method_getImplementation(setter);
        SEL       selector=method_getName(setter);
        NSString *name=[propertyName copy];

        /* Copied off the stack, and kept for good, as the method is. */
        id wrapper=[^(NSManagedObject *object,id value){
            [object _setValue:value forRelationshipNamed:name withSetter:original selector:selector];
        } copy];

        method_setImplementation(setter,imp_implementationWithBlock(wrapper));
    }
}

/* Installs the generated @dynamic accessor implementations
   (property/setProperty:, and add<Key>Object:-style mutators for
   to-manys) on the entity's managed object class, and fills the
   selector -> property map they dispatch through.  Historically this
   only ran while decoding a compiled model, so entities built in code
   answered valueForKey: but raised doesNotRecognizeSelector for a
   plain property message; it now also runs when the model is attached
   to a persistent store coordinator (see -_setInstantiated).
   Idempotent: class_addMethod leaves existing implementations alone
   and the map entries are simply rewritten. */
-(void)_installPropertyAccessors {
    if(_className==nil)
        return;

    Class class=NSClassFromString(_className);

    if(class==Nil)
        return;
    [SelectorMapLock() lock];
    NSMutableDictionary *map=(_selectorPropertyMap==nil)?[[NSMutableDictionary alloc] init]:[_selectorPropertyMap mutableCopy];

    for(NSPropertyDescription *property in _properties) {
        NSString *propertyName=[property name];

        /* One still being decoded has no name yet: an archive decodes a
           property's entity while the property is half made (a model's
           relationship reaching its entity before the entity's own
           decoding), and the entity, decoded, installs its accessors. The
           property gets them when its model is attached to a coordinator
           (-_setInstantiated), as every property does. */
        if([propertyName length]==0)
            continue;

        NSString *upperName=[[[propertyName substringToIndex:1] uppercaseString] stringByAppendingString:[propertyName substringFromIndex: 1]];
        SEL       selector;

        /* The accessor ABI must match the property's DECLARED type on
           the subclass: "@property (nonatomic) float x;" needs an IMP
           that returns float in the FP register - the object-typed IMP
           would leave an NSNumber in the integer register and the
           caller would read garbage.  Classes without a matching
           @property declaration (or with an object-typed one) get the
           object accessors, as before. */
        IMP  getterIMP=(IMP)getValue;
        IMP  setterIMP=(IMP)setValue;
        char getterTypes[4]={'@','@',':',0};
        char setterTypes[5]={'v','@',':','@',0};
        char encoding=declaredPropertyTypeEncoding(class,propertyName);

        if(encoding!=0 && encoding!='@'){
            IMP scalarGetter=NULL,scalarSetter=NULL;

            scalarAccessorsForEncoding(encoding,&scalarGetter,&scalarSetter);
            if(scalarGetter!=NULL){
                getterIMP=scalarGetter;
                setterIMP=scalarSetter;
                getterTypes[0]=encoding;
                setterTypes[3]=encoding;
            }
        }

        appendMethodToList(class,propertyName,getterIMP,getterTypes,&selector);
        [map setObject:property forKey:keyObjectForSelector(selector)];
        
        appendMethodToList(class,[NSString stringWithFormat: @"set%@:",upperName],setterIMP,setterTypes,&selector);
        [map setObject:property forKey:keyObjectForSelector(selector)];
        
        if([property isKindOfClass: [NSRelationshipDescription class]]) {
            NSRelationshipDescription *relationship= (NSRelationshipDescription *) property;
            
            if([relationship isToMany]){
                appendMethodToList(class,[NSString stringWithFormat: @"add%@Object:",upperName],(IMP)addObject,"v@:@",&selector);     
                [map setObject:property forKey:keyObjectForSelector(selector)];
                
                appendMethodToList(class,[NSString stringWithFormat: @"remove%@Object:",upperName],(IMP)removeObject,"v@:@",&selector);     
                [map setObject:property forKey:keyObjectForSelector(selector)];
                
                appendMethodToList(class,[NSString stringWithFormat: @"add%@:",upperName],(IMP)addObjectSet,"v@:@",&selector);     
                [map setObject:property forKey:keyObjectForSelector(selector)];
                
                appendMethodToList(class,[NSString stringWithFormat: @"remove%@:",upperName],(IMP)removeObjectSet,"v@:@",&selector);     
                [map setObject:property forKey:keyObjectForSelector(selector)];
            }
        }
    }
    publishSelectorMap(&_selectorPropertyMap,map);
    [SelectorMapLock() unlock];

    /* The properties the class sets with a setter of its own, which
       -setValue:forKey: calls (see NSManagedObject.m): worked out once,
       here, rather than on every set - and from the class, not from an
       object, whose class key-value observing may have swapped for one
       with setters of its own. */
    NSMutableSet *customSetters=[NSMutableSet set];

    for(NSString *propertyName in [self propertiesByName]){
        NSString *setterName=[NSString stringWithFormat:@"set%@%@:",[[propertyName substringToIndex:1] uppercaseString],[propertyName substringFromIndex:1]];
        Method    setter=class_getInstanceMethod(class,NSSelectorFromString(setterName));

        if(setter!=NULL && !_NSManagedObjectIMPIsGeneratedAccessor(method_getImplementation(setter))){
            [customSetters addObject:propertyName];
            if([[[self propertiesByName] objectForKey:propertyName] isKindOfClass:[NSRelationshipDescription class]])
                wrapRelationshipSetter(setter,propertyName);
        }
    }
    if(![_propertyNamesWithCustomSetters isEqualToSet:customSetters]){
        NSSet *previous=_propertyNamesWithCustomSetters;

        _propertyNamesWithCustomSetters=[customSetters copy];
        [previous autorelease];
    }
}

-(id)_rowLayout {
    return _rowLayout;
}

-(BOOL)_hasCustomSetterForPropertyNamed:(NSString *)name {
    return [_propertyNamesWithCustomSetters containsObject:name];
}

/* Called when the model this entity belongs to is attached to a
   persistent store coordinator: the entity is in use from here on
   (description setters refuse changes) and its accessor
   implementations must exist no matter how the entity was built. */
-(void)_setInstantiated {
    _hasBeenInstantiated = YES;
    [self _installPropertyAccessors];
    /* Once: a model attached to another coordinator is the same model. */
    if(_cachedPropertiesByName==nil)
     [self _cachePropertiesByName];
}

/* -propertiesByName, -attributesByName and -relationshipsByName, kept once
   the entity is in use (made anew on every call until then): a read asks
   them for every row. */
-(void)_cachePropertiesByName {
    /* Autoreleased, not released: a caller may be holding one it was
       given, unretained, as it could when each call made a new one. */
    [_cachedPropertiesByName autorelease];
    _cachedPropertiesByName=nil;
    [_cachedAttributesByName autorelease];
    _cachedAttributesByName=nil;
    [_cachedRelationshipsByName autorelease];
    _cachedRelationshipsByName=nil;
    [_rowLayout autorelease];   /* each row keeps the one it was made with */
    _rowLayout=nil;
    if(!_hasBeenInstantiated)
     return;
    _cachedPropertiesByName=[[self _propertiesByNameIncludingInherited] copy];
    _rowLayout=[[CDRowLayout alloc] initWithKeys:[_cachedPropertiesByName allKeys]];
    _cachedAttributesByName=[[self _propertiesByNameOfClass:[NSAttributeDescription class]] copy];
    _cachedRelationshipsByName=[[self _propertiesByNameOfClass:[NSRelationshipDescription class]] copy];
}

/* A property renamed: this entity's and its subentities' (which inherit
   it) made again. */
-(void)_forgetPropertiesByName {
    [self _cachePropertiesByName];
    for(NSEntityDescription *subentity in [_subentities allValues])
     [subentity _forgetPropertiesByName];
}


- (void) encodeWithCoder: (NSCoder *) coder {
    if(![coder allowsKeyedCoding])
	[NSException raise: NSInvalidArgumentException format: @"%@ can not encodeWithCoder:%@", [self class], [coder class]];

    if(_className!=nil)
	[coder encodeObject:_className forKey: @"NSClassNameForEntity"];
    [coder encodeObject:_name forKey: @"NSEntityName"];
    [coder encodeConditionalObject:_model forKey: @"NSManagedObjectModel"];
    /* the Apple-shaped dictionary plus the port's order side-key (see
       initWithCoder:) */
    [coder encodeObject:_propertiesByName forKey: @"NSProperties"];
    [coder encodeObject:[_properties valueForKey: @"name"] forKey: @"GSPropertyOrder"];
    if([_subentities count]>0)
	[coder encodeObject:_subentities forKey: @"NSSubentities"];
    [coder encodeConditionalObject:_superentity forKey: @"NSSuperentity"];
    if(_userInfo!=nil)
	[coder encodeObject:_userInfo forKey: @"NSUserInfo"];
    if(_versionHashModifier!=nil)
	[coder encodeObject:_versionHashModifier forKey: @"NSVersionHashModifier"];
    if(_renamingIdentifier!=nil)
	[coder encodeObject:_renamingIdentifier forKey: @"NSRenamingIdentifier"];
    if([_uniquenessConstraints count]>0)
	[coder encodeObject:_uniquenessConstraints forKey: @"NSUniquenessConstraints"];
    if([_compoundIndexes count]>0)
	[coder encodeObject:_compoundIndexes forKey: @"NSCompoundIndexes"];
    if([_indexes count]>0)
	[coder encodeObject:_indexes forKey: @"NSFetchIndexDescriptions"];
    /* Mirror Apple's momc: the flag is only written when YES. */
    if(_isAbstract)
	[coder encodeBool:YES forKey: @"NSIsAbstract"];
}


- (NSString *) description {
    return [NSString stringWithFormat: @"<NSEntityDescription %@>", _name];
}

/* The property-name candidates a generated accessor selector can
   stand for: "sourceText", "setSourceText:", "addTracksObject:",
   "removeTracksObject:", "addTracks:", "removeTracks:".  The inner
   name is tried both verbatim and with its first letter lowercased
   ("setURL:" names a property spelled "URL"). */
static void appendPropertyNameCandidates(NSMutableArray *candidates,NSString *selectorName){
   NSString *inner=nil;

   if([selectorName rangeOfString:@":"].location==NSNotFound){
    [candidates addObject:selectorName];
    return;
   }

   if([selectorName hasPrefix:@"set"] && [selectorName hasSuffix:@":"])
    inner=[selectorName substringWithRange:NSMakeRange(3,[selectorName length]-4)];
   else if([selectorName hasPrefix:@"add"] && [selectorName hasSuffix:@"Object:"])
    inner=[selectorName substringWithRange:NSMakeRange(3,[selectorName length]-10)];
   else if([selectorName hasPrefix:@"remove"] && [selectorName hasSuffix:@"Object:"])
    inner=[selectorName substringWithRange:NSMakeRange(6,[selectorName length]-13)];
   else if([selectorName hasPrefix:@"add"] && [selectorName hasSuffix:@":"])
    inner=[selectorName substringWithRange:NSMakeRange(3,[selectorName length]-4)];
   else if([selectorName hasPrefix:@"remove"] && [selectorName hasSuffix:@":"])
    inner=[selectorName substringWithRange:NSMakeRange(6,[selectorName length]-7)];

   if([inner length]==0)
    return;

   [candidates addObject:inner];
   [candidates addObject:[[[inner substringToIndex:1] lowercaseString]
       stringByAppendingString:[inner substringFromIndex:1]]];
}

-(NSPropertyDescription *)_propertyForSelector:(SEL) selector {
   id keyObject=keyObjectForSelector(selector);
   NSMutableArray *candidates=nil;
   NSEntityDescription *entity;

   for(entity = self; entity; entity = [entity superentity]) {
    NSDictionary          *map=loadSelectorMap(&entity->_selectorPropertyMap);
    NSPropertyDescription *result=[map objectForKey:keyObject];
    
	if(result)
     return result;

    /* The names to try, made only when a map misses: every -valueForKey:
       comes here, and a read of many rows asks the same few. */
    if(candidates==nil){
     candidates=[NSMutableArray array];
     appendPropertyNameCandidates(candidates,NSStringFromSelector(selector));
    }

    /* Name-based resolution: the map above keys selectors by pointer,
       which misses when the dispatched selector is a typed one (the ng
       runtime interns typed and untyped selectors separately), and is
       empty for entities built programmatically - the accessor name
       itself is the reliable identity. */
    for(NSString *candidate in candidates){
     result=[entity->_propertiesByName objectForKey:candidate];

     if(result){
      /* Found by name: remembered under the selector, once the entity is
         in use and its properties can no longer change. */
      if(_hasBeenInstantiated){
       [SelectorMapLock() lock];
       if(_selectorPropertyMap!=nil && [_selectorPropertyMap objectForKey:keyObject]==nil){
        NSMutableDictionary *map=[_selectorPropertyMap mutableCopy];

        [map setObject:result forKey:keyObject];
        publishSelectorMap(&_selectorPropertyMap,map);
       }
       [SelectorMapLock() unlock];
      }
      return result;
     }
    }
   }
   return nil;
}


- (BOOL) _hasBeenInstantiated {
    return _hasBeenInstantiated;
}


+(NSEntityDescription *)entityForName: (NSString *)entityName inManagedObjectContext:(NSManagedObjectContext *)context {
   NSDictionary *entities=[[[context persistentStoreCoordinator] managedObjectModel] entitiesByName];
    
   return [entities objectForKey:entityName];
}


+ insertNewObjectForEntityForName:(NSString *)entityName inManagedObjectContext:(NSManagedObjectContext *)context {
   NSEntityDescription *entity=[self entityForName:entityName inManagedObjectContext:context];
   NSString            *className=[entity managedObjectClassName];
   Class                class;
 
   if(className){
    class = NSClassFromString(className);

    /* Apple falls back rather than messaging Nil into a silent no-op
       (the fault-realization path already behaves this way). */
    if(class == Nil){
     NSLog(@"Unable to find class %@ specified by entity %@ in the runtime, using NSManagedObject",className,[entity name]);
     class = [NSManagedObject class];
    }
   }
   else {
    NSLog(@"Entity %@ has no managedObjectClassName set, using NSManagedObject",[entity name]);

    class = [NSManagedObject class];
   }
   
   return [[[class alloc] initWithEntity: entity insertIntoManagedObjectContext: context] autorelease];
}


-(NSManagedObjectModel *)managedObjectModel {
   return _model;
}

-(NSString *)name {
   return _name;
}


-(BOOL)isAbstract {
   return _isAbstract;
}


-(NSString *)managedObjectClassName {
   if(_className==nil)
    return @"NSManagedObject";
    
   return _className;
}


-(NSArray *)properties {
   /* Apple includes inherited properties, each once: the entity's own,
      then each superentity's it does not shadow.  Insertion order at
      every level - a deterministic instance of Apple's unspecified
      (dictionary-driven) order; see the header note. */
   if(_superentity==nil)
    return [[_properties copy] autorelease];

   NSMutableArray *result=[NSMutableArray arrayWithArray:_properties];
   NSMutableSet   *names=[NSMutableSet setWithArray:[_properties valueForKey:@"name"]];

   for(NSEntityDescription *check=_superentity;check!=nil;check=check->_superentity){
    for(NSPropertyDescription *property in check->_properties){
     if([names containsObject:[property name]])
      continue;
     [names addObject:[property name]];
     [result addObject:property];
    }
   }
   return result;
}


-(NSArray *)subentities {
   return [_subentities allValues];
}


-(NSDictionary *)userInfo {
   return (_userInfo!=nil)?_userInfo:[NSDictionary dictionary];
}


-(void)setName:(NSString *)value {
   NSString *old;

   if(_hasBeenInstantiated) {
    NSLog(@"Attempt to modify entity after instantiating it.");
    return;
   }
   
   old=[_name retain];
   value=[value copy];
   [_name release];
   _name=value;
   /* The model looks its entities up by name; keep it in step. */
   if(_model!=nil && ![old isEqualToString:value])
    [_model _entity:self didChangeNameFrom:old];
   [old release];
}

/* Sent by -[NSManagedObjectModel setEntities:].  Not retained: the model
   owns its entities. */
-(void)_setManagedObjectModel:(NSManagedObjectModel *)model {
   _model=model;
}


- (void) setAbstract: (BOOL) value {
    if(_hasBeenInstantiated) {
	NSLog(@"Attempt to modify entity after instantiating it.");
	return;
    }
    
    _isAbstract=value;
}


- (void) setManagedObjectClassName: (NSString *) value {
    if(_hasBeenInstantiated) {
	NSLog(@"Attempt to modify entity after instantiating it.");
	return;
    }
    
    value=[value copy];
    [_className release];
    _className=value;
}


- (void) setProperties: (NSArray *) value {
   if(_hasBeenInstantiated) {
    NSLog(@"Attempt to modify entity after instantiating it.");
    return;
   }

   NSMutableArray *properties=[[NSMutableArray alloc] init];
   NSMutableDictionary *byName=[[NSMutableDictionary alloc] init];

   for(NSPropertyDescription *property in value){
    [properties addObject:property];
    [byName setObject:property forKey:[property name]];
    [property _setEntity:self];
   }

   [_properties release];
   _properties=properties;
   [_propertiesByName release];
   _propertiesByName=byName;

   /* A property marked indexed before it joined: its index now. */
   for(NSPropertyDescription *property in _properties)
    if([property _takeIndexedFlag])
     [self _property:property setIndexed:YES];
}


/* Sent by -[NSPropertyDescription setName:] for a property of this entity. */
- (void) _property: (NSPropertyDescription *) property didChangeNameFrom: (NSString *) oldName {
   if(oldName!=nil && [_propertiesByName objectForKey:oldName]==property)
    [_propertiesByName removeObjectForKey:oldName];
   if([property name]!=nil)
    [_propertiesByName setObject:property forKey:[property name]];
   [self _forgetPropertiesByName];
}


- (void) setSubentities: (NSArray *) value {
    if(_hasBeenInstantiated) {
	NSLog(@"Attempt to modify entity after instantiating it.");
	return;
    }
    
    NSMutableDictionary *table=[[NSMutableDictionary alloc] init];

    for(NSEntityDescription *entity in value){
	[table setObject:entity forKey:[entity name]];
	if(entity->_superentity!=self){
	    [entity->_superentity release];
	    entity->_superentity=[self retain];
	}
    }

    [_subentities release];
    _subentities=table;
}


- (void) setUserInfo: (NSDictionary *) value {
    if(_hasBeenInstantiated) {
	NSLog(@"Attempt to modify entity after instantiating it.");
	return;
    }
    
    value=[value copy];
    [_userInfo release];
    _userInfo=value;
}


-(NSEntityDescription *)superentity {
   return _superentity;
}


-(NSDictionary *)subentitiesByName {
   return (_subentities!=nil)?_subentities:[NSDictionary dictionary];
}


-(NSDictionary *)_propertiesByNameOfClass:(Class)kind {
   NSMutableDictionary *result=[NSMutableDictionary dictionary];
   NSDictionary *all=[self propertiesByName];

   for(NSString *name in all){
    NSPropertyDescription *check=[all objectForKey:name];

    if([check isKindOfClass:kind]){
     [result setObject:check forKey:[check name]];
    }
   }
      
   return result;
}


-(NSDictionary *)attributesByName {
   if(_cachedAttributesByName!=nil)
    return _cachedAttributesByName;
   return [self _propertiesByNameOfClass:[NSAttributeDescription class]];
}


-(NSDictionary *)propertiesByName {
   if(_cachedPropertiesByName!=nil)
    return _cachedPropertiesByName;
   return [self _propertiesByNameIncludingInherited];
}


/* Apple includes inherited properties: an entity's propertiesByName covers
   its own properties plus those of every superentity (a subentity's own
   property shadows a same-named inherited one). */
-(NSDictionary *)_propertiesByNameIncludingInherited {
   if(_superentity==nil)
    return _propertiesByName;

   NSMutableDictionary *result=[NSMutableDictionary dictionary];
   NSEntityDescription *check;

   for(check=self;check!=nil;check=check->_superentity){
    for(NSString *name in check->_propertiesByName){
     if([result objectForKey:name]==nil)
      [result setObject:[check->_propertiesByName objectForKey:name] forKey:name];
    }
   }

   return result;
}


-(NSDictionary *)relationshipsByName {
   if(_cachedRelationshipsByName!=nil)
    return _cachedRelationshipsByName;
   return [self _propertiesByNameOfClass:[NSRelationshipDescription class]];
}


-(NSArray *)relationshipsWithDestinationEntity:(NSEntityDescription *)entity {
   NSMutableArray *result=[NSMutableArray array];

   /* Those that lead to entity - by their destination, not the entity
      that holds them - inherited ones included, as on Apple. */
   for(NSPropertyDescription *check in [self properties]){
    if([check isKindOfClass:[NSRelationshipDescription class]]){
     if([[(NSRelationshipDescription *)check destinationEntity] isEqual:entity])
      [result addObject:check];
    }
   }
   
   return result;
}

-(NSData *)versionHash {
   NSMutableArray *components=[NSMutableArray array];
   NSMutableArray *propertyHashes=[NSMutableArray array];

   [components addObject:(_name!=nil)?_name:@""];
   [components addObject:_isAbstract?@"1":@"0"];
   if(_versionHashModifier!=nil)
    [components addObject:_versionHashModifier];

   /* Matching Apple, uniqueness constraints form part of the version
      hash.  Attribute descriptions and name strings hash identically,
      and the component is only added when constraints exist so that
      models without any keep their historical hashes. */
   if([_uniquenessConstraints count]>0){
    NSMutableArray *normalized=[NSMutableArray array];

    for(NSArray *constraint in _uniquenessConstraints){
     NSMutableArray *names=[NSMutableArray array];

     for(id element in constraint)
      [names addObject:[element isKindOfClass:[NSString class]]?element:[(NSPropertyDescription *)element name]];

     [normalized addObject:[names componentsJoinedByString:@","]];
    }

    [components addObject:[NSString stringWithFormat:@"constraints:%@",[normalized componentsJoinedByString:@";"]]];
   }

   /* name-sorted, not model-ordered: reordering properties must not
      change the version hash */
   for(NSString *propertyName in [[_propertiesByName allKeys] sortedArrayUsingSelector:@selector(compare:)]){
    NSPropertyDescription *property=[_propertiesByName objectForKey:propertyName];

    /* Transient properties are never persisted, so they play no part
       in store compatibility: adding or removing one must not demand
       a migration.  (Mac-arbitrated by
       NSTransientRelationshipTests' compatibility test.) */
    if([property isTransient])
     continue;

    NSData                *hash=[property versionHash];
    NSMutableString       *hex=[NSMutableString string];
    const uint8_t         *bytes=[hash bytes];
    NSUInteger             i,length=[hash length];

    for(i=0;i<length;i++)
     [hex appendFormat:@"%02x",bytes[i]];

    [propertyHashes addObject:hex];
   }

   [components addObjectsFromArray:propertyHashes];

   return _NSCoreDataDigestForComponents(components);
}


-(NSString *)versionHashModifier {
   return _versionHashModifier;
}


-(NSArray *)uniquenessConstraints {
   return (_uniquenessConstraints!=nil)?_uniquenessConstraints:[NSArray array];
}


-(void)setUniquenessConstraints:(NSArray *)value {
   if(_hasBeenInstantiated) {
    NSLog(@"Attempt to modify entity after instantiating it.");
    return;
   }

   value=[value copy];
   [_uniquenessConstraints release];
   _uniquenessConstraints=value;
}


-(NSArray *)compoundIndexes {
   return (_compoundIndexes!=nil)?_compoundIndexes:[NSArray array];
}


-(void)setCompoundIndexes:(NSArray *)value {
   if(_hasBeenInstantiated) {
    NSLog(@"Attempt to modify entity after instantiating it.");
    return;
   }

   value=[value copy];
   [_compoundIndexes release];
   _compoundIndexes=value;
}


-(NSArray *)indexes {
   return (_indexes!=nil)?_indexes:[NSArray array];
}


-(void)setIndexes:(NSArray *)value {
   if(_hasBeenInstantiated) {
    NSLog(@"Attempt to modify entity after instantiating it.");
    return;
   }

   value=[value copy];
   for(NSFetchIndexDescription *index in _indexes)
    if([index entity]==self && ![value containsObject:index])
     [index _setEntity:nil];
   for(NSFetchIndexDescription *index in value)
    [index _setEntity:self];
   [_indexes release];
   _indexes=value;
}

/* An index of one property, named after it: what -setIndexed: makes. */
-(NSFetchIndexDescription *)_singlePropertyIndexFor:(NSPropertyDescription *)property {
   NSFetchIndexElementDescription *element=[[[NSFetchIndexElementDescription alloc] initWithProperty:property
                                                                                      collationType:NSFetchIndexElementTypeBinary] autorelease];

   return [[[NSFetchIndexDescription alloc] initWithName:[property name] elements:[NSArray arrayWithObject:element]] autorelease];
}

static BOOL indexIsOnlyOf(NSFetchIndexDescription *index,NSPropertyDescription *property){
   NSArray *elements=[index elements];

   if([elements count]!=1)
    return NO;

   NSFetchIndexElementDescription *element=[elements objectAtIndex:0];

   /* Apple's rule: an ascending binary index of the property alone,
      partial or not. */
   return [element collationType]==NSFetchIndexElementTypeBinary && [element isAscending] &&
          [[element propertyName] isEqualToString:[property name]];
}

-(BOOL)_propertyIsIndexed:(NSPropertyDescription *)property {
   for(NSFetchIndexDescription *index in _indexes)
    if(indexIsOnlyOf(index,property))
     return YES;

   return NO;
}

-(void)_property:(NSPropertyDescription *)property setIndexed:(BOOL)value {
   if(value==[self _propertyIsIndexed:property])
    return;

   NSMutableArray *indexes=[NSMutableArray arrayWithArray:[self indexes]];

   if(value)
    [indexes addObject:[self _singlePropertyIndexFor:property]];
   else {
    for(NSFetchIndexDescription *index in [[indexes copy] autorelease])
     if(indexIsOnlyOf(index,property))
      [indexes removeObject:index];
   }
   [self setIndexes:indexes];
}


-(void)setVersionHashModifier:(NSString *)value {
   if(_hasBeenInstantiated) {
    NSLog(@"Attempt to modify entity after instantiating it.");
    return;
   }

   value=[value copy];
   [_versionHashModifier release];
   _versionHashModifier=value;
}


/* Apple semantics: an unset renaming identifier reads as the name;
   the raw value stays nil so serializers can tell "defaulted" from
   "explicitly set".  Does not participate in the version hash. */
-(NSString *)renamingIdentifier {
   return (_renamingIdentifier!=nil)?_renamingIdentifier:_name;
}


-(void)setRenamingIdentifier:(NSString *)value {
   value=[value copy];
   [_renamingIdentifier release];
   _renamingIdentifier=value;
}


-(BOOL)isKindOfEntity:(NSEntityDescription *)entity {
   return [self _isKindOfEntity:entity];
}

-(BOOL)_isKindOfEntity:(NSEntityDescription *)other {
   NSEntityDescription *check=self;
   
   for(;check!=nil;check=check->_superentity)
    if(check==other)
     return YES;
   
   return NO;
}

@end
