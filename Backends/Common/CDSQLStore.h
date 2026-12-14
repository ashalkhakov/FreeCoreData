/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */

#import <CoreData/CoreData.h>

/* The SQL half of a persistent store, shared by the backends that speak to
   a SQL database over a network.

   Everything that does not depend on which database is at the other end
   lives here: the schema (the same one the in-tree SQLite store keeps),
   object IDs, faulting, predicate and sort translation, saving,
   relationship writing, batch requests, optimistic locking, persistent
   history and in-place migration.  That is the great majority of a
   backend.

   A backend subclasses CDSQLStore and supplies two things: a driver (open a
   connection, run a statement, read a result, reopen after a drop) and a
   dialect (how this database spells the handful of things SQL databases
   disagree about).  Both are the methods below marked "subclasses".

   The division is not a guess: it is what was left over after the
   PostgreSQL and MySQL backends were written independently and compared.

   This is public-API-only code - it builds against Apple's CoreData as
   well as this framework - with one exception, persistent history, which
   needs API that only FreeCoreData publishes and is switched off when it is
   not there. */

@protocol CDSQLResult;

/* The option keys a backend publishes under its own name; the values are
   shared, so a store reads them with either spelling. */
extern NSString * const CDSQLStoreSchemaNameOption;
extern NSString * const CDSQLStoreMigrateSchemaOption;

@interface CDSQLStore : NSIncrementalStore {
    NSString *_schemaName;                  /* the schema, or database, if any */
    NSMutableDictionary *_entityIDs;        /* entity name -> NSNumber (Z_ENT) */
    NSMutableDictionary *_entityNamesByID;  /* NSNumber (Z_ENT) -> entity name */
    NSMutableDictionary *_entityIDLists;    /* entity name -> its and its subentities' Z_ENTs, as SQL ("3, 4") */
    NSMutableDictionary *_rowVersions;      /* "table/pk" -> NSNumber (Z_OPT) */
    unsigned long long _writeGeneration;    /* writes made, against rows read ahead */
    NSMutableDictionary *_rowSQL;           /* the SQL a row of an entity is written with */
    /* External binary data, when the options name a CDExternalDataStore:
       where it is kept, the names the request being executed has
       written (taken away again if it fails) and those it let go of
       (taken away when it succeeds). */
    id _externalDataStore;
    NSMutableArray *_externalDataWritten;
    NSMutableArray *_externalDataReleased;
    BOOL _historyTracking;
    BOOL _postsRemoteChangeNotification;
    BOOL _inTransaction;
}

/* Drops everything this store owns at `url`: the whole schema when the
   options name one, otherwise the store's own Z_ tables.  For tests and for
   tools that need to start from a clean database; there is no Core Data API
   for destroying a store. */
/* Metadata for the store the options name - the schema, for a server that
   holds more than one store per database.  Declared here because this pair
   is the port's, not Apple's: on Apple's CoreData these compile and work
   when called directly, but its coordinator has no way to call them, so
   +metadataForPersistentStoreOfType:URL:options:error: there still reaches
   the default schema. */
+ (NSDictionary *)metadataForPersistentStoreWithURL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error;
+ (BOOL)setMetadata:(NSDictionary *)metadata forPersistentStoreWithURL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error;

+ (BOOL)destroyStoreAtURL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error;

@end

/* ------------------------------------------------------------------ */
/* Running statements: what a backend's dialect and driver call back    */
/* into.                                                               */
/* ------------------------------------------------------------------ */

/* Regular expression syntaxes an ICU pattern can be written in. */
typedef enum {
    CDSQLRegularExpressionPostgreSQL,   /* PostgreSQL's advanced regular expressions */
    CDSQLRegularExpressionPCRE          /* PCRE2, as MariaDB's REGEXP */
} CDSQLRegularExpressionSyntax;

@interface CDSQLStore (CDSQLStatements)

/* Run a statement, with `$1`-style placeholders filled from `parameters`
   (NSString, NSData or NSNull).  Reconnects and tries again when the
   connection was lost and no transaction of ours was open. */
- (id<CDSQLResult>)execute:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error;
- (BOOL)command:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error;
- (BOOL)command:(NSString *)sql parameters:(NSArray *)parameters affected:(long long *)affected error:(NSError **)error;
/* The same for a statement run again and again with other parameters, which
   the driver may prepare once on the server (-runPreparedSQL:...). */
- (id<CDSQLResult>)executePrepared:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error;
- (BOOL)preparedCommand:(NSString *)sql parameters:(NSArray *)parameters affected:(long long *)affected error:(NSError **)error;
- (BOOL)tableExists:(NSString *)name;

/* An identifier, quoted the way both dialects accept (MySQL is asked for
   ANSI_QUOTES when it connects). */
- (NSString *)quoted:(NSString *)identifier;

/* An ICU pattern, matched against the whole string as MATCHES matches it,
   rewritten in another syntax so that it matches exactly the same strings;
   nil for a pattern outside the part of ICU's syntax this can rewrite
   exactly (see the implementation for which part that is). */
- (NSString *)wholeStringRegularExpression:(NSString *)pattern syntax:(CDSQLRegularExpressionSyntax)syntax;

/* The schema (in MySQL, the database) this store was confined to, or nil. */
- (NSString *)schemaName;

/* A stable key derived from the schema name, for whatever kind of lock the
   dialect uses to serialize creating a store. */
- (long long)creationLockKey;
- (long long)lockKeyForName:(NSString *)name;

@end

/* ------------------------------------------------------------------ */
/* What a backend supplies: the driver.                               */
/* ------------------------------------------------------------------ */

@interface CDSQLStore (CDSQLDriver)

/* Open a connection for this store's URL and options, or answer NO.  A
   subclass also creates and selects the schema or database here, and sets
   up whatever session state it needs. */
- (BOOL)openConnectionWithURL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error;
- (void)closeConnection;

/* Run one statement.  Reconnecting and retrying is the caller's business;
   this just tries. */
- (id<CDSQLResult>)runSQL:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error;

/* Run one statement the store runs again and again with other parameters
   - a row written - and so worth preparing once on the server and keeping,
   for this connection, until it is closed or reopened.  The SQL text is
   the same each time; the parameters differ.  CDSQLStore's own runs it
   as -runSQL:parameters:error: does, for a driver that cannot. */
- (id<CDSQLResult>)runPreparedSQL:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error;

/* How many rows the last statement changed. */
- (long long)rowsAffected;

/* Whether the last failure means the connection itself is gone, and how to
   get a new one. */
- (BOOL)connectionIsLost;
- (BOOL)reopenConnectionWithError:(NSError **)error;

@end

/* ------------------------------------------------------------------ */
/* What a backend supplies: the dialect.                              */
/* ------------------------------------------------------------------ */

@interface CDSQLStore (CDSQLDialect)

/* Identifiers */
- (NSUInteger)maximumIdentifierLength;
- (NSString *)schemaConceptName;                     /* "schema" or "database", for messages */

/* Types.  columnTypeForAttribute: is the DDL spelling; introspectedTypeFor:
   is what the database's own catalogue calls it, which is what migration
   compares against. */
- (NSString *)columnTypeForAttributeType:(NSUInteger)attributeType;
- (NSString *)introspectedTypeForColumnType:(NSString *)columnType;
- (NSString *)autoIncrementingPrimaryKeyType;        /* for the history tables */
- (BOOL)columnTypeChangeIsSafeFrom:(NSString *)from to:(NSString *)to;

/* Values */
- (NSString *)likeEscapeClause;                      /* ESCAPE '\', doubled on MySQL */

/* How many bound parameters one statement may carry.  A predicate that
   would need more than this - an IN list of a hundred thousand names - is
   evaluated in memory instead. */
- (NSUInteger)maximumBoundParameters;

/* Comparisons */
- (NSString *)caseInsensitiveLikeClauseForColumn:(NSString *)column placeholder:(NSString *)placeholder;
- (NSString *)caseSensitiveLikeClauseForColumn:(NSString *)column placeholder:(NSString *)placeholder;
- (NSString *)codePointOrderedColumn:(NSString *)column isText:(BOOL)isText;

/* Where nothing (NULL) sorts.  Core Data's SQLite store has it less than
   any value - first ascending, last descending - and so does every store
   here: a backend whose server orders it otherwise answers the clause that
   says so (PostgreSQL's " NULLS FIRST"), or "" when its server already
   agrees.  Optional: without it, the server's own order. */
- (NSString *)nullsOrderingForAscending:(BOOL)ascending;

/* MATCHES, as a regular expression the server evaluates.  The pattern is
   the predicate's own (ICU's syntax, matched against the whole string);
   the first method answers what to bind for it, or nil where this server
   cannot match it exactly - a pattern outside what it translates, or a
   case-insensitive match it cannot express - which leaves the comparison
   to be evaluated in memory.  The second is the clause, over what the
   first answered.  Optional: a backend without them evaluates every
   MATCHES in memory. */
- (NSString *)regularExpressionForPattern:(NSString *)pattern caseInsensitive:(BOOL)caseInsensitive;
- (NSString *)regularExpressionClauseForColumn:(NSString *)column placeholder:(NSString *)placeholder caseInsensitive:(BOOL)caseInsensitive;

/* Arrays of values: a Transformable attribute whose userInfo names an
   element type under CDArrayElementType ("String", "Integer 64", "Date"
   ...).  Such a value is kept as JSON, in a column of arrayColumnType, and
   a predicate over its elements is asked of a row source that makes a row
   of each element:

     (SELECT COUNT(*) FROM <elementsOfArrayColumn:...> WHERE <valueOfArrayElement:...> = $1) > 0

   elementsOfArrayColumn:elementType:alias: is that row source, named
   alias; valueOfArrayElement:elementType: is an element's value in it, of
   the SQL type a column of the element type has (NULL for a JSON null),
   so that it compares as such a column does; lengthOfArrayColumn: is how
   many elements a value has, NULL for none. */
- (NSString *)arrayColumnType;
- (NSString *)elementsOfArrayColumn:(NSString *)column elementType:(NSUInteger)elementType alias:(NSString *)alias;
- (NSString *)valueOfArrayElement:(NSString *)alias elementType:(NSUInteger)elementType;
- (NSString *)lengthOfArrayColumn:(NSString *)column;

/* Statements that differ */
- (NSString *)upsertClauseForColumns:(NSArray *)columns keyColumns:(NSArray *)keyColumns;
/* An UPDATE of rows rows of table in one statement, each to values of its
   own and each only while its row is still the version expected - so that
   how many rows it changed says whether any was not.  Its parameters, a
   row after another: the row's key, the version expected, then its values
   for columns, whose SQL types are types.  CDSQLStore's answers nil, for a
   dialect that cannot, whose rows are updated one at a time. */
- (NSString *)batchUpdateSQLForTable:(NSString *)table columns:(NSArray *)columns columnTypes:(NSArray *)types rows:(NSUInteger)rows;
/* Reserves count keys of a root entity's key space in one statement,
   answering the last of them (the block ends there), or 0. */
- (long long)allocatePrimaryKeys:(long long)count forRootEntityID:(long long)entityID error:(NSError **)error;
- (long long)insertHistoryTransactionWithParameters:(NSArray *)parameters error:(NSError **)error;

/* Introspection */
- (NSString *)tableExistsSQL;                        /* $1 is the table name */
- (NSString *)columnsInTableSQL;                     /* $1 is the table; columns: name, type, generated */
- (NSString *)tablesInSchemaSQL;
- (NSString *)indexesInSchemaSQL;                    /* one column: the index's name */
- (BOOL)introspectedColumnIsGenerated:(NSString *)flag;

/* Indexes.  Whether an index can be partial (CREATE INDEX ... WHERE);
   without, a fetch index's partial predicate is dropped and the index
   covers every row.  And what an indexed column is written as - MySQL
   indexes only a prefix of a text or blob column.  Both optional. */
- (BOOL)supportsPartialIndexes;
- (NSString *)indexedColumn:(NSString *)column attributeType:(NSUInteger)attributeType;
/* Spatial indexes, optional: an R-tree fetch index of two elements, a
   point's, kept as the database keeps points - what follows ON <table> in
   its CREATE INDEX - and the condition that the point of two columns lies
   in a box, low[0..1] to high[0..1], which that index serves.  Without,
   the index is a B-tree of the columns. */
- (NSString *)spatialIndexOfColumns:(NSArray *)columns;
- (NSString *)spatialConditionOfColumns:(NSArray *)columns low:(const double *)low high:(const double *)high;

/* Migration DDL */
- (NSString *)renameColumnSQLForTable:(NSString *)table from:(NSString *)oldName definition:(NSString *)definition;
- (NSString *)changeColumnTypeSQLForTable:(NSString *)table column:(NSString *)column definition:(NSString *)definition;
/* An expression's value as a column of the given DDL type is to hold it,
   where the database does not convert it on assignment by itself
   (PostgreSQL); optional. */
- (NSString *)expression:(NSString *)expression castToColumnType:(NSString *)type;
- (NSString *)dropTableSQLForTable:(NSString *)table;
- (BOOL)dropSchemaWithError:(NSError **)error;

/* Creating a store: the lock that serializes two clients doing it at once,
   and whether the DDL it runs is transactional (PostgreSQL yes, MySQL no). */
- (BOOL)takeCreationLockWithError:(NSError **)error;
- (void)releaseCreationLock;
- (BOOL)runsDDLInTransactions;

@end

/* ------------------------------------------------------------------ */
/* What a backend supplies: results.                                  */
/* ------------------------------------------------------------------ */

@protocol CDSQLResult <NSObject>
- (NSUInteger)rowCount;
- (BOOL)isNullAtRow:(NSUInteger)row column:(NSUInteger)column;
- (NSString *)stringAtRow:(NSUInteger)row column:(NSUInteger)column;
- (long long)longLongAtRow:(NSUInteger)row column:(NSUInteger)column;
- (double)doubleAtRow:(NSUInteger)row column:(NSUInteger)column;
- (NSData *)dataAtRow:(NSUInteger)row column:(NSUInteger)column;
@end
