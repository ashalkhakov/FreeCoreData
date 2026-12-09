/* Copyright (c) 2008 Dan Knapp

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import <Foundation/NSObject.h>

@class NSManagedObjectID, NSEntityDescription, NSManagedObjectContext, NSPropertyDescription, NSMutableDictionary, NSDictionary, NSError, NSArray, NSMutableSet, NSMutableOrderedSet;

@interface NSManagedObject : NSObject {
    NSManagedObjectID *_objectID;
    NSManagedObjectContext *_context;
    BOOL _isFault;
    NSDictionary *_committedValues;
    NSMutableDictionary *_changedValues;
    unsigned long long _storeVersion;
    /* The row a fetch read for this fault, until its first read takes it
       (or the object goes away), and how many writes its store had made
       then. */
    id _prefetchedRow;
    unsigned long long _prefetchedGeneration;
    /* The coordinator's row cache, while this object holds its row there
       (registered in a root context under a permanent ID): let go of when
       it is unregistered or goes away, from whatever thread. */
    id _rowCacheHold;
}

- initWithEntity:(NSEntityDescription *)entity insertIntoManagedObjectContext:(NSManagedObjectContext *)context;

- (NSEntityDescription *)entity;
- (NSManagedObjectID *)objectID;
- self;

- (NSManagedObjectContext *)managedObjectContext;
- (BOOL)isInserted;
- (BOOL)isUpdated;
- (BOOL)isDeleted;

/* YES when the object is inserted, deleted, or has unsaved changed
   values (transient properties included), matching Apple. */
- (BOOL)hasChanges;
- (BOOL)isFault;
- (BOOL)hasFaultForRelationshipNamed:(NSString *)key;

- (void)awakeFromFetch;
- (void)awakeFromInsert;
- (void)prepareForDeletion;
/* The persistent properties whose values differ from those last read
   or saved: one set back to its saved value is left out, as on Apple,
   though the object is still updated. */
- (NSDictionary *)changedValues;
/* YES when changedValues has anything in it. */
- (BOOL)hasPersistentChangedValues;
- (NSDictionary *)committedValuesForKeys:(NSArray *)keys;
- (void)dealloc;
- (void)didSave;
- (void)willTurnIntoFault;
- (void)didTurnIntoFault;
- (void)willSave;

- valueForKey:(NSString *)key;
- (void)setValue:value forKey:(NSString *)key;
- (NSMutableSet *)mutableSetValueForKey:(NSString *)key;
- (NSMutableOrderedSet *)mutableOrderedSetValueForKey:(NSString *)key;
- primitiveValueForKey:(NSString *)key;
- (void)setPrimitiveValue:(id)value forKey:(NSString *)key;

- (BOOL)validateValue:(id *)value forKey:(NSString *)key error:(NSError **)error;
- (BOOL)validateForDelete:(NSError **)error;
- (BOOL)validateForInsert:(NSError **)error;
- (BOOL)validateForUpdate:(NSError **)error;

+ (BOOL)automaticallyNotifiesObserversForKey:(NSString *)key;
- (void)didAccessValueForKey:(NSString *)key;
- (void)willAccessValueForKey:(NSString *)key;

@end
