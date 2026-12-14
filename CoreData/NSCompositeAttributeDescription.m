/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import <CoreData/NSCompositeAttributeDescription.h>
#import <CoreData/NSEntityDescription.h>
#import <Foundation/Foundation.h>

@interface NSPropertyDescription(VersionHashPrivate)
- (void)_appendVersionHashComponents:(NSMutableArray *)components;
@end

@interface NSEntityDescription(Private)
- (BOOL)_hasBeenInstantiated;
@end

@implementation NSCompositeAttributeDescription

-init {
   if((self=[super init])==nil)
    return nil;

   _attributeType=NSCompositeAttributeType;
   return self;
}

-initWithCoder:(NSCoder *)coder {
   if((self=[super initWithCoder:coder])==nil)
    return nil;

   _attributeType=NSCompositeAttributeType;
   _elements=[[coder decodeObjectForKey:@"NSCompositeElements"] copy];
   return self;
}

-(void)encodeWithCoder:(NSCoder *)coder {
   [super encodeWithCoder:coder];
   if(_elements!=nil)
    [coder encodeObject:_elements forKey:@"NSCompositeElements"];
}

-(void)dealloc {
   [_elements release];
   [super dealloc];
}

-(NSString *)description {
   return [NSString stringWithFormat:@"<NSCompositeAttributeDescription: %@ (%@)>",[self name],[[_elements valueForKey:@"name"] componentsJoinedByString:@", "]];
}

/* As Apple's: a dictionary, whatever the model says. */
-(NSString *)attributeValueClassName {
   return @"NSDictionary";
}

/* As Apple's: a dictionary of the elements' values, and nothing else -
   not even nil. */
-(void)setDefaultValue:(id)value {
   if(![value isKindOfClass:[NSDictionary class]])
    [NSException raise:NSInvalidArgumentException format:@"Unsupported default value for composite. Must be an NSDictionary."];
   [super setDefaultValue:value];
}

-(NSArray *)elements {
   return _elements;
}

-(void)setElements:(NSArray *)value {
   if([_entity _hasBeenInstantiated]){
    NSLog(@"Attempt to modify entity after instantiating it.");
    return;
   }

   value=[value copy];
   [_elements release];
   _elements=value;
}

/* The elements are part of the hash: a composite whose elements change is
   another attribute, whose columns a store has to migrate. */
-(void)_appendVersionHashComponents:(NSMutableArray *)components {
   [super _appendVersionHashComponents:components];
   for(NSAttributeDescription *element in _elements)
    [components addObject:[[element versionHash] description]];
}

@end
