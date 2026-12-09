/* Copyright (c) 2008 Dan Knapp

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import <CoreData/NSPropertyDescription.h>

typedef enum {
    NSNoActionDeleteRule,
    NSNullifyDeleteRule,
    NSCascadeDeleteRule,
    NSDenyDeleteRule
} NSDeleteRule;

@interface NSRelationshipDescription : NSPropertyDescription {
    NSDeleteRule _deleteRule;
    BOOL _isOrdered;
    NSEntityDescription *_destinationEntity;
    NSRelationshipDescription *_inverseRelationship;
    NSUInteger _maxCount;
    NSUInteger _minCount;
    NSString *_destinationEntityName;
    NSString *_inverseRelationshipName;
    /* The placeholder every object's unread to-many of it shares
       (NSManagedObject.m's CDRelationshipFault), made when first wanted. */
    id _toManyFault;
}

- (BOOL)isToMany;
- (BOOL)isOrdered;
- (int)maxCount;
- (int)minCount;
- (NSDeleteRule)deleteRule;
- (NSEntityDescription *)destinationEntity;
- (NSRelationshipDescription *)inverseRelationship;

- (void)setOrdered:(BOOL)value;
- (void)setMaxCount:(int)value;
- (void)setMinCount:(int)value;
- (void)setDeleteRule:(NSDeleteRule)value;
- (void)setDestinationEntity:(NSEntityDescription *)value;
- (void)setInverseRelationship:(NSRelationshipDescription *)value;

@end
