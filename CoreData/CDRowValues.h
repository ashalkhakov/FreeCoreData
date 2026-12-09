/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.
   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */

#import <Foundation/Foundation.h>

@class NSEntityDescription;

/* The property names of an entity, in order, each with its index: made
   once per entity and shared by all its rows (as Apple's known-keys
   dictionaries share their keys). */
@interface CDRowLayout : NSObject {
@public
   NSUInteger  _count;
   __unsafe_unretained NSString **_keys;   /* retained by hand */
   NSMapTable *_indexes;   /* name -> index + 1 */
}
- (instancetype)initWithKeys:(NSArray *)keys;
/* The index of key, or NSNotFound. */
- (NSUInteger)indexOfKey:(id)key;
@end

/* A row's values, or an object's saved values: a dictionary whose keys are
   its entity's property names, kept once in the layout, and whose values
   are an array in the same allocation - a pointer a property, where a
   dictionary keeps an entry each. A key the layout does not know is kept
   aside, in an ordinary dictionary. Not safe to change from two threads,
   as no mutable dictionary is; a row, once made, is only read. */
@interface CDRowValues : NSMutableDictionary {
   CDRowLayout         *_layout;
   NSUInteger           _count;
   NSMutableDictionary *_overflow;
}
/* An empty one, for keys of layout. */
+ (instancetype)newWithLayout:(CDRowLayout *)layout;
/* An empty one for the properties of entity, or an ordinary mutable
   dictionary when entity has no layout yet (it is not in use). */
+ (NSMutableDictionary *)newForEntity:(NSEntityDescription *)entity;
/* A copy of values, as one for entity: compact, of values' layout when it
   is one, else of entity's; an ordinary copy when entity has no layout. */
+ (NSDictionary *)newCopyOf:(NSDictionary *)values forEntity:(NSEntityDescription *)entity;
@end
