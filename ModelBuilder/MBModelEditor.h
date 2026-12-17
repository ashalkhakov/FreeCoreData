/* ModelBuilder — one model version, edited.  The coordinator the rest of
   the editor works through: it holds the version as a live
   NSManagedObjectModel read from and written back to its contents XML
   (CDModelCompiler and CDModelSerializer, momc's parser and its inverse),
   makes every structural change to it, records each change's inverse on
   the undo manager it is given, and says when the model changed.

   The app's MBDocument has one for the version being edited and gives it
   the document's undo manager; a host that keeps the XML as text of its
   own (UDCode's) gives it none, and the text's undo is the undo.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license. */
#pragma once
#import <AppKit/AppKit.h>
#import <CoreData/CoreData.h>

/* Posted (object: the model editor) after every change to the model:
   once for an edit's (see -beginEdit:), when it ends. */
extern NSString *const MBModelEditorDidChangeNotification;
/* Posted (object: the model editor) when the selection changes: inside
   an edit, when it ends, after the model's change. */
extern NSString *const MBModelEditorSelectionDidChangeNotification;

typedef NS_ENUM(NSInteger, MBSelectionKind) {
  MBSelectionNone = 0,
  MBSelectionEntity,
  MBSelectionAttribute,
  MBSelectionRelationship,
  MBSelectionFetchRequest,
  MBSelectionConfiguration,
  MBSelectionFetchIndex,
  MBSelectionComposite,
  MBSelectionCompositeElement
};

/* What is selected, by name, so that it outlives the model being
   rebuilt (removal, reparenting and configurations recompile it): an
   entity; an attribute, relationship or fetch index of an entity; a fetch
   request; a configuration (the implicit Default is "Default": a model
   that declares a configuration of that name has no implicit one), and
   perhaps an entity picked on its page; a composite, or an element of
   one (name the composite's, elementName the element's). */
@interface MBSelection : NSObject <NSCopying>
@property (nonatomic, readonly) MBSelectionKind kind;
@property (nonatomic, copy, readonly) NSString *entityName;
@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly) NSString *configurationName;
@property (nonatomic, copy, readonly) NSString *elementName;
+ (instancetype)selectionOfKind:(MBSelectionKind)kind
                     entityName:(NSString *)entityName
                           name:(NSString *)name
              configurationName:(NSString *)configurationName;
+ (instancetype)entityNamed:(NSString *)name;
+ (instancetype)fetchRequestNamed:(NSString *)name;
+ (instancetype)configurationNamed:(NSString *)name;
+ (instancetype)compositeNamed:(NSString *)name;
+ (instancetype)element:(NSString *)element ofCompositeNamed:(NSString *)name;
/* The composite's own, or one of its elements'. */
@property (nonatomic, readonly, getter=isOfComposite) BOOL ofComposite;
@end

/* A new attribute description like `attribute`, of `cls` (a composite's,
   a plain one's): its name, type (but a composite's), flags, default
   (a dictionary for a composite only),
   validation, versioning, user info and momc's metadata (the composite
   it is made from, scalar).  Apple's -copy would copy, this port's gives
   the same object. */
NSAttributeDescription *MBAttributeLike(NSAttributeDescription *attribute, Class cls);

@interface MBModelEditor : NSObject

/* An editor of a new model with one entity, or of the version a contents
   XML describes. */
- (instancetype)initWithUndoManager:(NSUndoManager *)undoManager;
- (instancetype)initWithContentsXML:(NSString *)xml
                        undoManager:(NSUndoManager *)undoManager
                              error:(NSError **)error;

/* Where the inverses go; nil records none. */
@property (nonatomic, weak) NSUndoManager *undoManager;

/* The version, as a live model. */
@property (nonatomic, strong, readonly) NSManagedObjectModel *model;

/* Canvas geometry per entity name: {"positionX","positionY","width",
   "height"} string values, preserved through the <elements> section. */
@property (nonatomic, strong, readonly) NSMutableDictionary *entityLayouts;

/* Entities placed on the diagram: each named entity's geometry (as in
   entityLayouts; NSNull: none), a structural change that records the
   geometry each had before, named by the edit around it. */
- (void)placeEntities:(NSDictionary *)layouts;
/* Geometry the diagram gave entities that had none it could use (none at
   all, or the same place as another's): kept so that the file has it when
   it is saved, and no edit (nothing to undo, no change told, the document
   not marked edited). */
- (void)keepLayouts:(NSDictionary *)layouts;

/* The version as contents XML, and the version a contents XML describes
   (not an edit: nothing is recorded, and a failure changes nothing). */
- (NSString *)contentsXML:(NSError **)error;
- (BOOL)readContentsXML:(NSString *)xml error:(NSError **)error;

/* What the window's parts show.  A rename keeps it (it follows the
   name); setting it posts MBModelEditorSelectionDidChangeNotification. */
@property (nonatomic, copy) MBSelection *selection;

/* The selection's objects, as the model has them now (nil where it names
   nothing that is there). */
- (NSEntityDescription *)selectedEntity;
- (NSPropertyDescription *)selectedProperty;
- (NSFetchRequest *)selectedFetchRequest;

- (NSArray *)sortedEntities;       /* the model's entities, by name */
- (NSArray *)configurationNames;   /* sorted */

/* The model's composites (its <composite> elements): name -> elements,
   kept beside the model, which has a composite only inside the
   attributes made from it.  Each composite attribute's elements are
   those of the composite it names, kept so through every change. */
@property (nonatomic, copy, readonly) NSDictionary *composites;
- (NSArray *)compositeNames;       /* sorted */
/* The elements of a composite, new objects, those of a composite inside
   it too: what an attribute made from it is given. */
- (NSArray *)resolvedElementsOfCompositeNamed:(NSString *)name;
/* What is made from a composite: "Entity.attribute" for an attribute,
   "Composite.element" for an element of another composite. */
- (NSArray *)usesOfCompositeNamed:(NSString *)name;
/* Composites, as structural changes that record their own inverses.
   Setting them replaces them all (an element edited is a new array).
   Add returns the new one's name; remove refuses one that is used;
   rename refuses a name taken, and renames what is made from it. */
- (void)setComposites:(NSDictionary *)composites;
- (void)setElements:(NSArray *)elements ofCompositeNamed:(NSString *)name;
- (NSString *)addComposite;
- (NSString *)addCompositeNamedLike:(NSString *)base;
- (BOOL)removeCompositeNamed:(NSString *)name error:(NSError **)error;
- (BOOL)renameCompositeNamed:(NSString *)name to:(NSString *)newName error:(NSError **)error;
/* The composite whose elements hold `element` itself, or nil. */
- (NSString *)compositeNameOfElement:(NSAttributeDescription *)element;
/* After an element was changed where it is (see MBCompositeElementEditor):
   each attribute made from its composite given it again. */
- (void)syncCompositeAttributes;

/* Says the model changed (MBModelEditorDidChangeNotification), now or,
   inside an edit, when it ends. */
- (void)noteModelChanged;

/* A property or a fetch index of an entity renamed, by its editor: the
   selection follows it. */
- (void)noteRenameOfKind:(MBSelectionKind)kind
                 inEntity:(NSString *)entityName
                     from:(NSString *)oldName
                       to:(NSString *)newName;

/* Undo.  An edit is everything between -beginEdit: and the matching
   -endEdit (they nest; the outermost pair is one undo step, named by the
   first name given).  Inside it, each change records its inverse:
   editors through -registerInverseValue:forKey:ofSubject: -- the previous
   value of an editor key, replayed on the description object's editor --
   and structural changes through the operations below, which record
   their own.  An edit that records nothing leaves no undo step. */
- (void)beginEdit:(NSString *)actionName;
- (void)endEdit;
- (void)setUndoActionName:(NSString *)name;   /* names the next edit */
- (void)registerInverseValue:(id)value forKey:(NSString *)key ofSubject:(id)subject;

/* The proxy to record the inverse of a change of another object's on
   (the document's versions), in the edit's undo step; nil without an
   undo manager. */
- (id)inverseFor:(id)target;

/* The model and its layouts replaced as they are: for an inverse that
   puts back what it recorded itself. */
- (void)replaceModel:(NSManagedObjectModel *)model layouts:(NSDictionary *)layouts;

/* Properties, as structural changes that record their own inverses. */
- (void)insertProperty:(NSPropertyDescription *)property
              intoEntity:(NSEntityDescription *)entity
                 atIndex:(NSUInteger)index;
- (void)removeProperty:(NSPropertyDescription *)property;
- (void)replaceProperty:(NSPropertyDescription *)current
           withProperty:(NSPropertyDescription *)replacement;

/* Entity lifecycle.  Renames re-key the layout sidecar and refuse
   duplicates; removal and reparenting are structural surgery performed
   at the model layer (CDModelMutator, beside the compiler and
   serializer), so momc renormalizes relationships, configurations,
   fetch templates and subentity wiring in one step and a failed edit
   leaves the model unchanged. */
- (NSString *)addEntity;                       /* returns the new name */
/* The same, its box placed where @a layout says (as in entityLayouts). */
- (NSString *)addEntityPlaced:(NSDictionary *)layout;
- (BOOL)renameEntityNamed:(NSString *)name to:(NSString *)newName;
- (BOOL)removeEntityNamed:(NSString *)name error:(NSError **)error;
- (BOOL)setParentOfEntityNamed:(NSString *)entityName
                            to:(NSString *)parentName   /* empty = detach */
                         error:(NSError **)error;

/* Fetch request template lifecycle.  Add picks the named entity, or
   the first entity when nil; rename refuses duplicates. */
- (NSString *)addFetchRequestForEntityNamed:(NSString *)entityName;
- (void)removeFetchRequestNamed:(NSString *)name;
- (BOOL)renameFetchRequestNamed:(NSString *)name to:(NSString *)newName;
- (void)setFetchRequest:(NSFetchRequest *)request forName:(NSString *)name;

/* Configurations, edited through CDModelMutator (add, remove, rename,
   membership toggling) so the compiler renormalizes each change -
   NSManagedObjectModel has no mutation API for them. */
- (NSString *)addConfiguration;
- (BOOL)removeConfigurationNamed:(NSString *)name error:(NSError **)error;
- (BOOL)renameConfiguration:(NSString *)name to:(NSString *)newName error:(NSError **)error;
- (BOOL)setEntityNamed:(NSString *)entityName
       inConfiguration:(NSString *)configurationName
                member:(BOOL)member
                 error:(NSError **)error;

@end
