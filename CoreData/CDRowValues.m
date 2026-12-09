/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.
   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */

#import "CDRowValues.h"
#import "NSEntityDescription-Private.h"
#import <objc/runtime.h>

@implementation CDRowLayout

-(instancetype)initWithKeys:(NSArray *)keys {
   NSUInteger i;

   _count=[keys count];
   _keys=(__unsafe_unretained NSString **)calloc(_count>0?_count:1,sizeof(NSString *));
   _indexes=[[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsStrongMemory|NSPointerFunctionsObjectPersonality
                                      valueOptions:NSPointerFunctionsOpaqueMemory|NSPointerFunctionsIntegerPersonality
                                          capacity:_count];
   for(i=0;i<_count;i++){
    _keys[i]=[[keys objectAtIndex:i] copy];
    NSMapInsert(_indexes,_keys[i],(void *)(uintptr_t)(i+1));
   }
   return self;
}

-(void)dealloc {
   NSUInteger i;

   for(i=0;i<_count;i++)
    [_keys[i] release];
   free(_keys);
   [_indexes release];
   [super dealloc];
}

-(NSUInteger)indexOfKey:(id)key {
   uintptr_t index;

   if(key==nil)
    return NSNotFound;
   index=(uintptr_t)NSMapGet(_indexes,key);
   return (index==0)?NSNotFound:(NSUInteger)(index-1);
}

@end

/* The values, one a key of the layout, nil where there is none: in the
   same allocation, after the instance variables. */
static inline id *CDSlots(CDRowValues *values){
   return (id *)((char *)values+class_getInstanceSize(object_getClass(values)));
}

@interface CDRowValuesEnumerator : NSEnumerator {
   CDRowValues  *_values;
   CDRowLayout  *_layout;
   NSUInteger    _next;
   NSEnumerator *_overflow;
}
-(instancetype)initWithValues:(CDRowValues *)values layout:(CDRowLayout *)layout overflow:(NSDictionary *)overflow;
@end

@implementation CDRowValues

+(instancetype)newWithLayout:(CDRowLayout *)layout {
   CDRowValues *result=(CDRowValues *)NSAllocateObject(self,layout->_count*sizeof(id),NULL);

   result->_layout=[layout retain];
   return result;
}

+(NSMutableDictionary *)newForEntity:(NSEntityDescription *)entity {
   CDRowLayout *layout=[entity _rowLayout];

   if(layout==nil)
    return (id)[[NSMutableDictionary alloc] init];   /* a plain one: no layout yet */
   return [self newWithLayout:layout];
}

+(NSDictionary *)newCopyOf:(NSDictionary *)values forEntity:(NSEntityDescription *)entity {
   CDRowLayout *layout=[values isKindOfClass:[CDRowValues class]]?((CDRowValues *)values)->_layout:[entity _rowLayout];

   if(layout==nil)
    return [values copy];

   CDRowValues *result=[self newWithLayout:layout];

   for(id key in values)
    [result setObject:[values objectForKey:key] forKey:key];
   return result;
}

-(void)dealloc {
   id         *slots=CDSlots(self);
   NSUInteger  i;

   for(i=0;i<_layout->_count;i++)
    [slots[i] release];
   [_layout release];
   [_overflow release];
   [super dealloc];
}

-(instancetype)init {
   return self;
}

-(instancetype)initWithCapacity:(NSUInteger)capacity {
   return self;
}

-(NSUInteger)count {
   return _count+[_overflow count];
}

-(id)objectForKey:(id)key {
   NSUInteger index=[_layout indexOfKey:key];

   if(index!=NSNotFound)
    return CDSlots(self)[index];
   return [_overflow objectForKey:key];
}

-(void)setObject:(id)object forKey:(id)key {
   NSUInteger index;

   if(object==nil)
    [NSException raise:NSInvalidArgumentException format:@"Tried to add nil value for key '%@' to dictionary",key];
   if(key==nil)
    [NSException raise:NSInvalidArgumentException format:@"Tried to add nil key to dictionary"];

   index=[_layout indexOfKey:key];
   if(index!=NSNotFound){
    id *slots=CDSlots(self);
    id  old=slots[index];

    slots[index]=[object retain];
    if(old==nil)
     _count++;
    else
     [old release];
    return;
   }
   if(_overflow==nil)
    _overflow=[[NSMutableDictionary alloc] init];
   [_overflow setObject:object forKey:key];
}

-(void)removeObjectForKey:(id)key {
   NSUInteger index=[_layout indexOfKey:key];

   if(index!=NSNotFound){
    id *slots=CDSlots(self);

    if(slots[index]!=nil){
     [slots[index] release];
     slots[index]=nil;
     _count--;
    }
    return;
   }
   [_overflow removeObjectForKey:key];
}

-(void)removeAllObjects {
   id         *slots=CDSlots(self);
   NSUInteger  i;

   for(i=0;i<_layout->_count;i++){
    [slots[i] release];
    slots[i]=nil;
   }
   _count=0;
   [_overflow removeAllObjects];
}

-(NSEnumerator *)keyEnumerator {
   return [[[CDRowValuesEnumerator alloc] initWithValues:self layout:_layout overflow:_overflow] autorelease];
}

-(NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state objects:(id *)stackbuf count:(NSUInteger)len {
   id         *slots=CDSlots(self);
   NSUInteger  index=state->state;
   NSUInteger  produced=0;

   /* The layout's keys that have a value, then the keys kept aside (the
      offset into them in extra[0]: GNUstep's NSDictionary has no fast
      enumeration of its own to fall back on). */
   state->mutationsPtr=(unsigned long *)&_count;
   state->itemsPtr=stackbuf;
   while(index<_layout->_count && produced<len){
    if(slots[index]!=nil)
     stackbuf[produced++]=_layout->_keys[index];
    index++;
   }
   state->state=index;
   if(produced<len && [_overflow count]>0){
    NSArray    *aside=[_overflow allKeys];
    NSUInteger  offset=state->extra[0];

    while(offset<[aside count] && produced<len)
     stackbuf[produced++]=[aside objectAtIndex:offset++];
    state->extra[0]=offset;
   }
   return produced;
}

/* A copy is a compact one too, of the same layout. */
-(id)copyWithZone:(NSZone *)zone {
   return [self mutableCopyWithZone:zone];
}

-(id)mutableCopyWithZone:(NSZone *)zone {
   CDRowValues *copy=[CDRowValues newWithLayout:_layout];
   id          *from=CDSlots(self),*to=CDSlots(copy);
   NSUInteger   i;

   for(i=0;i<_layout->_count;i++)
    to[i]=[from[i] retain];
   copy->_count=_count;
   if([_overflow count]>0)
    copy->_overflow=[_overflow mutableCopy];
   return copy;
}

@end

@implementation CDRowValuesEnumerator

-(instancetype)initWithValues:(CDRowValues *)values layout:(CDRowLayout *)layout overflow:(NSDictionary *)overflow {
   _values=[values retain];
   _layout=layout;
   _overflow=[[overflow keyEnumerator] retain];
   return self;
}

-(void)dealloc {
   [_values release];
   [_overflow release];
   [super dealloc];
}

-(id)nextObject {
   id *slots=CDSlots(_values);

   while(_next<_layout->_count){
    NSUInteger index=_next++;

    if(slots[index]!=nil)
     return _layout->_keys[index];
   }
   return [_overflow nextObject];
}

@end
