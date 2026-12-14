/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import <CoreData/NSAttributeDescription.h>

/* An attribute made of other attributes, its elements (Apple: macOS 14,
   iOS 17).  Its value is a dictionary of the elements' values by their
   names, and nil when it has none; an element may itself be a composite,
   whose value is then a dictionary within it.  A key path through it,
   "location.latitude", works in a predicate and a sort descriptor as an
   attribute's own name does.

   The SQLite store keeps each element in a column of its own, named as
   Apple's are: Z and the element's name in capitals, the first free of
   Z<NAME>, Z<NAME>1, ... where two properties of a table share a name.
   An element left out of the dictionary is a NULL column, and a row whose
   elements are all NULL reads back as nil.

   Unlike Apple's, whose atomic stores refuse a model with a composite
   attribute ("Core Data provided atomic stores do not support composite
   attributes", seen on macOS), the in-memory and XML stores here keep
   one: the in-memory store as the dictionary, the XML store as its
   keyed archive. */
@interface NSCompositeAttributeDescription : NSAttributeDescription {
    NSArray *_elements;
}

/* The elements: attribute descriptions, composites among them.  An
   element belongs to no entity. */
- (NSArray *)elements;
- (void)setElements:(NSArray *)value;

@end
