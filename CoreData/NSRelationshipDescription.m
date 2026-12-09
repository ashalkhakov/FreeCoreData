/* Copyright (c) 2008 Dan Knapp
   Portions Copyright (c) Christopher J. W. Lloyd / Cocotron Project (https://github.com/cjwl/cocotron)

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import <CoreData/NSRelationshipDescription.h>
#import <CoreData/NSEntityDescription.h>
#import <Foundation/Foundation.h>

@interface NSPropertyDescription(VersionHashPrivate)
- (void)_appendVersionHashComponents:(NSMutableArray *)components;
@end

@implementation NSRelationshipDescription

/* A relationship made in code nullifies, as on Apple (and as Xcode's
   editor makes one): deleting its destination takes it out of the objects
   that refer to it. */
-init {
   if((self=[super init])!=nil)
    _deleteRule=NSNullifyDeleteRule;
   return self;
}

-initWithCoder: (NSCoder *) coder {
   if(![coder allowsKeyedCoding])
    [NSException raise: NSInvalidArgumentException format: @"%@ can not initWithCoder:%@", [self class], [coder class]];

   [super initWithCoder:coder];
   
   _deleteRule = [coder decodeIntForKey: @"NSDeleteRule"];
   _destinationEntity = [coder decodeObjectForKey: @"NSDestinationEntity"];
   _inverseRelationship = [coder decodeObjectForKey: @"NSInverseRelationship"];
   _optional = [coder decodeBoolForKey: @"NSIsOptional"];
   _isOrdered = [coder decodeBoolForKey: @"NSIsOrdered"];
   _maxCount = [coder decodeIntForKey: @"NSMaxCount"];
   _minCount = [coder decodeIntForKey: @"NSMinCount"];
       
   _destinationEntityName= [[coder decodeObjectForKey: @"_NSDestinationEntityName"] copy];
   _inverseRelationshipName= [[coder decodeObjectForKey: @"_NSInverseRelationshipName"] copy];
       
   return self;
}


/* The names of the destination entity and of the inverse.  The objects,
   once linked, are the authority -- they may have been renamed since --
   and the names decoded from an archive stand in only until they are. */
- (NSString *) _destinationEntityName {
   return (_destinationEntity!=nil)?[_destinationEntity name]:_destinationEntityName;
}

- (NSString *) _inverseRelationshipName {
   return (_inverseRelationship!=nil)?[_inverseRelationship name]:_inverseRelationshipName;
}

- (void) dealloc {
   [_destinationEntityName release];
   [_inverseRelationshipName release];
   [_toManyFault release];
   [super dealloc];
}

/* The one to-many placeholder of this relationship, made by faultClass the
   first time - on whichever thread asks first; another that made one too
   lets its own go. */
- (id) _toManyFaultOfClass: (Class) faultClass {
   id fault=(id)__atomic_load_n((void **)&_toManyFault,__ATOMIC_ACQUIRE);

   if(fault==nil){
    id    made=[(id)[faultClass alloc] performSelector:@selector(initWithRelationship:) withObject:self];
    void *expected=NULL;

    if(__atomic_compare_exchange_n((void **)&_toManyFault,&expected,(void *)made,0,__ATOMIC_ACQ_REL,__ATOMIC_ACQUIRE))
     fault=made;
    else {
     [made release];
     fault=(id)expected;
    }
   }
   return fault;
}


- (void) encodeWithCoder: (NSCoder *) coder {
   [super encodeWithCoder:coder];

   [coder encodeInt:_deleteRule forKey: @"NSDeleteRule"];
   /* NSIsOptional is encoded (and decoded) by NSPropertyDescription. */
   if(_isOrdered)
    [coder encodeBool:_isOrdered forKey: @"NSIsOrdered"];
   [coder encodeConditionalObject:_destinationEntity forKey: @"NSDestinationEntity"];
   [coder encodeConditionalObject:_inverseRelationship forKey: @"NSInverseRelationship"];
   [coder encodeInt:_maxCount forKey: @"NSMaxCount"];
   [coder encodeInt:_minCount forKey: @"NSMinCount"];

   NSString *destinationEntityName=[self _destinationEntityName];
   NSString *inverseRelationshipName=[self _inverseRelationshipName];

   if(destinationEntityName!=nil)
    [coder encodeObject:destinationEntityName forKey: @"_NSDestinationEntityName"];
   if(inverseRelationshipName!=nil)
    [coder encodeObject:inverseRelationshipName forKey: @"_NSInverseRelationshipName"];
}


- (NSString *) description {
    return [NSString stringWithFormat: @"<NSRelationshipDescription: %@->%@>",
		     _propertyName, [self _destinationEntityName]];
}


- (BOOL) isToMany {
   /* A relationship is to-one when its maximum count is exactly one;
      the minimum count only expresses whether it is mandatory.  A max
      count of zero means "unbounded", i.e. to-many. */
   return (_maxCount==1)?NO:YES;
}


- (BOOL) isOrdered {
   return _isOrdered;
}


- (void) setOrdered: (BOOL) value {
    if([_entity _hasBeenInstantiated]) {
	NSLog(@"Attempt to modify entity after instantiating it.");
	return;
    }

    _isOrdered = value;
}


- (int) maxCount {
    return _maxCount;
}


- (int) minCount {
    return _minCount;
}


- (NSDeleteRule) deleteRule {
    return _deleteRule;
}


- (NSEntityDescription *) destinationEntity {
    return _destinationEntity;
}


- (NSRelationshipDescription *) inverseRelationship {
    return _inverseRelationship;
}


- (void) setMaxCount: (int) value {
    if([_entity _hasBeenInstantiated]) {
	NSLog(@"Attempt to modify entity after instantiating it.");
	return;
    }
    
    _maxCount = value;
}


- (void) setMinCount: (int) value {
    if([_entity _hasBeenInstantiated]) {
	NSLog(@"Attempt to modify entity after instantiating it.");
	return;
    }
    
    _minCount = value;
}


- (void) setDeleteRule: (NSDeleteRule) value {
    if([_entity _hasBeenInstantiated]) {
	NSLog(@"Attempt to modify entity after instantiating it.");
	return;
    }
    
    _deleteRule = value;
}


- (void) setDestinationEntity: (NSEntityDescription *) value {
    if([_entity _hasBeenInstantiated]) {
	NSLog(@"Attempt to modify entity after instantiating it.");
	return;
    }
    
    _destinationEntity = value;
    /* Not a copy of its name: that went stale -- and, unretained, dangling
       -- the moment the entity was renamed. */
    [_destinationEntityName release];
    _destinationEntityName = nil;
}


- (void) setInverseRelationship: (NSRelationshipDescription *) value {
    if([_entity _hasBeenInstantiated]) {
	NSLog(@"Attempt to modify entity after instantiating it.");
	return;
    }
    
    _inverseRelationship = value;
    [_inverseRelationshipName release];
    _inverseRelationshipName = nil;
}


- (void) _appendVersionHashComponents: (NSMutableArray *) components {
    NSString *destinationName=[self _destinationEntityName];

    [super _appendVersionHashComponents:components];
    [components addObject:(destinationName!=nil)?destinationName:@""];
    [components addObject:[self isToMany]?@"1":@"0"];
    [components addObject:[NSString stringWithFormat:@"%d",(int)_deleteRule]];
    [components addObject:[NSString stringWithFormat:@"%lu",(unsigned long)_minCount]];
    [components addObject:[NSString stringWithFormat:@"%lu",(unsigned long)_maxCount]];
    /* Only when set, so the hashes of existing unordered models do not
       change. */
    if(_isOrdered)
     [components addObject:@"ordered"];
}


@end
