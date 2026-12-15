/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */

/* The PostgreSQL half of a SQL store: the libpq driver, and the places
   where PostgreSQL's SQL differs from the next database's.  Everything
   else - the schema, faulting, predicates, saving, batch requests,
   locking, history, migration - is in CDSQLStore, which this subclasses. */

#import "CDPostgreSQLStore.h"

#import <libpq-fe.h>

NSString * const CDPostgreSQLStoreType=@"CDPostgreSQLStore";

/* The option keys under this backend's own name; the values are the shared
   ones, so a store reads them whichever spelling an application uses. */
NSString * const CDPostgreSQLSchemaNameOption=@"CDSQLStoreSchemaName";
NSString * const CDPostgreSQLMigrateSchemaOption=@"CDSQLStoreMigrateSchema";

#define CONNECTION ((PGconn *)_connection)

/* ------------------------------------------------------------------ */
#pragma mark - Results
/* ------------------------------------------------------------------ */

@interface CDPostgreSQLResult : NSObject <CDSQLResult> {
   PGresult *_result;
}
-(instancetype)initWithResult:(PGresult *)result;
@end

@implementation CDPostgreSQLResult

-(instancetype)initWithResult:(PGresult *)result {
   if((self=[super init])==nil)
    return nil;
   _result=result;
   return self;
}

-(void)dealloc {
   if(_result!=NULL)
    PQclear(_result);
   [super dealloc];
}

-(NSUInteger)rowCount {
   return (NSUInteger)PQntuples(_result);
}

-(BOOL)isNullAtRow:(NSUInteger)row column:(NSUInteger)column {
   return PQgetisnull(_result,(int)row,(int)column)?YES:NO;
}

-(NSString *)stringAtRow:(NSUInteger)row column:(NSUInteger)column {
   if([self isNullAtRow:row column:column])
    return nil;

   return [NSString stringWithUTF8String:PQgetvalue(_result,(int)row,(int)column)];
}

-(long long)longLongAtRow:(NSUInteger)row column:(NSUInteger)column {
   return atoll(PQgetvalue(_result,(int)row,(int)column));
}

-(double)doubleAtRow:(NSUInteger)row column:(NSUInteger)column {
   return atof(PQgetvalue(_result,(int)row,(int)column));
}

/* bytea comes back in its text form, which libpq turns back into bytes. */
-(NSData *)dataAtRow:(NSUInteger)row column:(NSUInteger)column {
   if([self isNullAtRow:row column:column])
    return nil;

   size_t         length=0;
   unsigned char *bytes=PQunescapeBytea((const unsigned char *)PQgetvalue(_result,(int)row,(int)column),&length);

   if(bytes==NULL)
    return nil;

   NSData *data=[NSData dataWithBytes:bytes length:length];

   PQfreemem(bytes);

   return data;
}

@end

@implementation CDPostgreSQLStore

-(void)dealloc {
   [_prepared release];
   _prepared=nil;   /* CDSQLStore's dealloc closes the connection, which empties it */
   [super dealloc];
}

/* Linking the library is enough to make the store type available. */
+(void)load {
   [NSPersistentStoreCoordinator registerStoreClass:self forStoreType:CDPostgreSQLStoreType];
}

+(NSString *)type {
   return CDPostgreSQLStoreType;
}

-(NSString *)type {
   return CDPostgreSQLStoreType;
}

/* ------------------------------------------------------------------ */
#pragma mark - Driver
/* ------------------------------------------------------------------ */

static NSError *postgresError(PGconn *connection,NSInteger code,NSString *message){
   const char *reason=(connection!=NULL)?PQerrorMessage(connection):NULL;
   NSString   *detail=(reason!=NULL && *reason!='\0')?[NSString stringWithUTF8String:reason]:@"unknown PostgreSQL error";

   return [NSError errorWithDomain:NSCocoaErrorDomain code:code userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"%@: %@",message,detail] forKey:NSLocalizedDescriptionKey]];
}

/* A parameter in the text form libpq sends: binary values as the "\x..."
   literal PostgreSQL reads back as bytea. */
static NSString *postgresParameterText(id parameter){
   if(![parameter isKindOfClass:[NSData class]])
    return parameter;

   const unsigned char *bytes=[parameter bytes];
   NSUInteger           i,length=[parameter length];
   NSMutableString     *text=[NSMutableString stringWithCapacity:length*2+2];

   [text appendString:@"\\x"];
   for(i=0;i<length;i++)
    [text appendFormat:@"%02x",bytes[i]];

   return text;
}

-(BOOL)openConnectionWithURL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error {
   if(url==nil){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreInvalidTypeError userInfo:[NSDictionary dictionaryWithObject:@"CDPostgreSQLStoreType requires a postgresql:// URL" forKey:NSLocalizedDescriptionKey]];
    return NO;
   }

   NSString *schema=[options objectForKey:CDSQLStoreSchemaNameOption];

   /* PostgreSQL truncates an identifier longer than NAMEDATALEN-1 rather
      than refusing it, so two long schema names agreeing on their first 63
      bytes would quietly become one schema. */
   if([schema lengthOfBytesUsingEncoding:NSUTF8StringEncoding]>[self maximumIdentifierLength]){
    if(error!=NULL)
     *error=[NSError errorWithDomain:NSCocoaErrorDomain code:NSPersistentStoreInvalidTypeError userInfo:[NSDictionary dictionaryWithObject:[NSString stringWithFormat:@"The %@ name '%@' is longer than PostgreSQL's %lu-byte limit for identifiers, and would be truncated.",[self schemaConceptName],schema,(unsigned long)[self maximumIdentifierLength]] forKey:NSLocalizedDescriptionKey]];
    return NO;
   }

   /* libpq parses the URI itself, so the store URL goes as written. */
   PGconn *connection=PQconnectdb([[url absoluteString] UTF8String]);

   if(connection==NULL || PQstatus(connection)!=CONNECTION_OK){
    if(error!=NULL)
     *error=postgresError(connection,NSPersistentStoreOpenError,[NSString stringWithFormat:@"unable to connect to %@",url]);
    if(connection!=NULL)
     PQfinish(connection);
    return NO;
   }

   if(_connection!=NULL)
    PQfinish(CONNECTION);
   _connection=connection;
   [_prepared removeAllObjects];   /* they were the old connection's */

   if(schema!=nil && ![self _createAndSelectSchema:schema error:error]){
    PQfinish(CONNECTION);
    _connection=NULL;
    return NO;
   }

   return YES;
}

/* CREATE SCHEMA IF NOT EXISTS is no more atomic than CREATE TABLE IF NOT
   EXISTS: two connections running it together fail with a duplicate key on
   pg_namespace, so it is serialized by a lock of the same kind. */
-(BOOL)_createAndSelectSchema:(NSString *)schema error:(NSError **)error {
   NSString *key=[NSString stringWithFormat:@"%lld",[self creationLockKey]];

   if(![self command:[NSString stringWithFormat:@"SELECT pg_advisory_lock(%@)",key] parameters:nil error:error])
    return NO;

   BOOL created=[self command:[NSString stringWithFormat:@"CREATE SCHEMA IF NOT EXISTS %@",[self quoted:schema]] parameters:nil error:error];

   [self command:[NSString stringWithFormat:@"SELECT pg_advisory_unlock(%@)",key] parameters:nil error:NULL];

   if(!created)
    return NO;

   return [self command:[NSString stringWithFormat:@"SET search_path TO %@",[self quoted:schema]] parameters:nil error:error];
}

-(void)closeConnection {
   if(_connection!=NULL){
    PQfinish(CONNECTION);
    _connection=NULL;
   }
   [_prepared removeAllObjects];
}

/* The text of each parameter, or NULL for none: what libpq takes. */
static const char **postgresParameterValues(NSArray *parameters){
   int          count=(int)[parameters count];
   const char **values=(count>0)?calloc((size_t)count,sizeof(char *)):NULL;
   int          i;

   for(i=0;i<count;i++){
    id parameter=[parameters objectAtIndex:(NSUInteger)i];

    values[i]=(parameter==[NSNull null])?NULL:[postgresParameterText(parameter) UTF8String];
   }
   return values;
}

/* What a statement answered, or nil and the error. */
-(id<CDSQLResult>)_resultOf:(PGresult *)result sql:(NSString *)sql error:(NSError **)error {
   ExecStatusType status=(result!=NULL)?PQresultStatus(result):PGRES_FATAL_ERROR;

   if(status!=PGRES_COMMAND_OK && status!=PGRES_TUPLES_OK){
    if(error!=NULL)
     *error=postgresError(CONNECTION,NSPersistentStoreOperationError,[NSString stringWithFormat:@"'%@' failed",sql]);
    if(result!=NULL)
     PQclear(result);
    return nil;
   }

   /* PQcmdTuples belongs to the result, which the caller may let go before
      asking how many rows changed, so the count is kept here. */
   const char *tuples=PQcmdTuples(result);

   _rowsAffected=(tuples!=NULL && tuples[0]!='\0')?atoll(tuples):0;

   return [[[CDPostgreSQLResult alloc] initWithResult:result] autorelease];
}

-(id<CDSQLResult>)runSQL:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
   const char **values=postgresParameterValues(parameters);
   PGresult    *result=PQexecParams(CONNECTION,[sql UTF8String],(int)[parameters count],NULL,values,NULL,NULL,0);

   if(values!=NULL)
    free(values);
   return [self _resultOf:result sql:sql error:error];
}

/* Prepared on this connection the first time it is run (PQprepare), and
   after that executed by name: the server parses and plans it once. */
-(id<CDSQLResult>)runPreparedSQL:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
   NSString *name=[_prepared objectForKey:sql];

   if(name==nil){
    if(_prepared==nil)
     _prepared=[[NSMutableDictionary alloc] init];
    name=[NSString stringWithFormat:@"cd_%lu",(unsigned long)[_prepared count]+1];

    PGresult *prepared=PQprepare(CONNECTION,[name UTF8String],[sql UTF8String],(int)[parameters count],NULL);

    if([self _resultOf:prepared sql:sql error:error]==nil)
     return nil;
    [_prepared setObject:name forKey:sql];
   }

   const char **values=postgresParameterValues(parameters);
   PGresult    *result=PQexecPrepared(CONNECTION,[name UTF8String],(int)[parameters count],values,NULL,NULL,0);

   if(values!=NULL)
    free(values);
   return [self _resultOf:result sql:sql error:error];
}

-(long long)rowsAffected {
   return _rowsAffected;
}

-(BOOL)connectionIsLost {
   return (_connection==NULL || PQstatus(CONNECTION)!=CONNECTION_OK);
}

/* PQreset reuses the connection object with the parameters it was made
   with, so every PGconn * this store holds stays valid; the session state
   it does not carry over is put back. */
-(BOOL)reopenConnectionWithError:(NSError **)error {
   if(_connection==NULL)
    return NO;

   PQreset(CONNECTION);
   [_prepared removeAllObjects];   /* a new session has none of them */

   if(PQstatus(CONNECTION)!=CONNECTION_OK)
    return NO;

   if([self schemaName]!=nil)
    return [self command:[NSString stringWithFormat:@"SET search_path TO %@",[self quoted:[self schemaName]]] parameters:nil error:error];

   return YES;
}

/* ------------------------------------------------------------------ */
#pragma mark - Dialect
/* ------------------------------------------------------------------ */

-(NSUInteger)maximumIdentifierLength {
   return 63;
}

-(NSString *)schemaConceptName {
   return @"schema";
}

-(NSString *)columnTypeForAttributeType:(NSUInteger)attributeType {
   switch(attributeType){
    case NSInteger16AttributeType:      return @"smallint";
    case NSInteger32AttributeType:      return @"integer";
    case NSInteger64AttributeType:      return @"bigint";
    case NSBooleanAttributeType:        return @"boolean";
    case NSDoubleAttributeType:         return @"double precision";
    case NSFloatAttributeType:          return @"real";
    case NSDecimalAttributeType:        return @"numeric";
    case NSStringAttributeType:
    case NSURIAttributeType:            return @"text";
    case NSUUIDAttributeType:           return @"uuid";
    case NSDateAttributeType:           return @"double precision";
    case NSBinaryDataAttributeType:
    case NSTransformableAttributeType:
    default:                            return @"bytea";
   }
}

/* Arrays of values are jsonb.  Its elements come out as text, cast to the
   type a column of the element type has; a JSON null comes out NULL, and
   so does "NaN", the text a NaN is kept as, which no comparison in memory
   matches either. */
-(NSString *)arrayColumnType {
   return @"jsonb";
}

-(NSString *)elementsOfArrayColumn:(NSString *)column elementType:(NSUInteger)elementType alias:(NSString *)alias {
   return [NSString stringWithFormat:@"jsonb_array_elements_text(%@) AS %@(v)",column,alias];
}

-(NSString *)valueOfArrayElement:(NSString *)alias elementType:(NSUInteger)elementType {
   NSString *value=[NSString stringWithFormat:@"%@.v",alias];

   switch(elementType){
    case NSStringAttributeType:
     return value;
    case NSDoubleAttributeType:
    case NSFloatAttributeType:
    case NSDateAttributeType:
     return [NSString stringWithFormat:@"NULLIF(%@, 'NaN')::double precision",value];
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
     return [NSString stringWithFormat:@"(%@)::bigint",value];
    default:
     return [NSString stringWithFormat:@"(%@)::%@",value,[self columnTypeForAttributeType:elementType]];
   }
}

-(NSString *)lengthOfArrayColumn:(NSString *)column {
   return [NSString stringWithFormat:@"jsonb_array_length(%@)",column];
}

-(NSString *)introspectedTypeForColumnType:(NSString *)columnType {
   return columnType;   /* information_schema uses the same names */
}

-(NSString *)autoIncrementingPrimaryKeyType {
   return @"bigserial";
}

/* Widening only: every conversion here keeps the value it started with. */
-(BOOL)columnTypeChangeIsSafeFrom:(NSString *)from to:(NSString *)to {
   NSDictionary *widenings=[NSDictionary dictionaryWithObjectsAndKeys:
       [NSArray arrayWithObjects:@"integer",@"bigint",@"real",@"double precision",@"numeric",@"text",nil],@"smallint",
       [NSArray arrayWithObjects:@"bigint",@"double precision",@"numeric",@"text",nil],@"integer",
       [NSArray arrayWithObjects:@"numeric",@"text",nil],@"bigint",
       [NSArray arrayWithObjects:@"double precision",@"numeric",@"text",nil],@"real",
       [NSArray arrayWithObjects:@"numeric",@"text",nil],@"double precision",
       [NSArray arrayWithObjects:@"text",nil],@"numeric",
       [NSArray arrayWithObjects:@"text",nil],@"boolean",
       [NSArray arrayWithObjects:@"text",nil],@"uuid",
       nil];

   return [[widenings objectForKey:from] containsObject:to];
}

-(NSString *)likeEscapeClause {
   return @" ESCAPE '\\'";
}

/* PostgreSQL's LIKE is case-sensitive and ILIKE is its case-insensitive
   twin, so both halves of a wildcard match are one operator. */
-(NSString *)caseInsensitiveLikeClauseForColumn:(NSString *)column placeholder:(NSString *)placeholder {
   return [NSString stringWithFormat:@"%@ ILIKE %@%@",column,placeholder,[self likeEscapeClause]];
}

-(NSString *)caseSensitiveLikeClauseForColumn:(NSString *)column placeholder:(NSString *)placeholder {
   return [NSString stringWithFormat:@"%@ LIKE %@%@",column,placeholder,[self likeEscapeClause]];
}

/* MATCHES as ~, PostgreSQL's regular expression match, over the pattern
   rewritten in its syntax (CDSQLStore's "Regular expressions" says which
   patterns can be).  Case-insensitive matching is ~* there, whose idea of
   case is the database's locale rather than ICU's, so MATCHES[c] stays in
   memory. */
-(NSString *)regularExpressionForPattern:(NSString *)pattern caseInsensitive:(BOOL)caseInsensitive {
   if(caseInsensitive)
    return nil;

   return [self wholeStringRegularExpression:pattern syntax:CDSQLRegularExpressionPostgreSQL];
}

-(NSString *)regularExpressionClauseForColumn:(NSString *)column placeholder:(NSString *)placeholder caseInsensitive:(BOOL)caseInsensitive {
   return [NSString stringWithFormat:@"%@ ~ %@",column,placeholder];
}

/* Core Data's SQLite store orders text by code point (not as -compare:
   orders it in memory).  A database created with a language collation
   (en_US.utf8, say) orders "alan" before "Grace" instead, so an ordered
   comparison on text asks for the C collation. */
-(NSString *)codePointOrderedColumn:(NSString *)column isText:(BOOL)isText {
   if(!isText)
    return column;

   return [NSString stringWithFormat:@"%@ COLLATE \"C\"",column];
}

/* PostgreSQL has NULL greater than any value; Core Data, less. */
-(NSString *)nullsOrderingForAscending:(BOOL)ascending {
   return ascending?@" NULLS FIRST":@" NULLS LAST";
}

/* UPDATE ... FROM a VALUES list: each row's key, version expected and
   values, cast to the columns' types (a parameter is text), joined to the
   table on the key and the version. */
-(NSString *)batchUpdateSQLForTable:(NSString *)table columns:(NSArray *)columns columnTypes:(NSArray *)types rows:(NSUInteger)rows {
   NSUInteger      width=[columns count]+2,row,column;
   NSMutableArray *tuples=[NSMutableArray arrayWithCapacity:rows];
   NSMutableArray *names=[NSMutableArray arrayWithObjects:@"\"Z_PK\"",@"\"Z_OPT\"",nil];
   NSMutableArray *assignments=[NSMutableArray array];

   for(column=0;column<[columns count];column++){
    NSString *name=[self quoted:[columns objectAtIndex:column]];

    [names addObject:name];
    [assignments addObject:[NSString stringWithFormat:@"%@ = v.%@",name,name]];
   }
   [assignments addObject:@"\"Z_OPT\" = t.\"Z_OPT\" + 1"];

   for(row=0;row<rows;row++){
    NSMutableArray *values=[NSMutableArray arrayWithCapacity:width];

    for(column=0;column<width;column++){
     NSString *type=(column<2)?@"bigint":[types objectAtIndex:column-2];

     [values addObject:[NSString stringWithFormat:@"$%lu::%@",(unsigned long)(row*width+column+1),type]];
    }
    [tuples addObject:[NSString stringWithFormat:@"(%@)",[values componentsJoinedByString:@", "]]];
   }

   return [NSString stringWithFormat:@"UPDATE %@ AS t SET %@ FROM (VALUES %@) AS v(%@) WHERE t.\"Z_PK\" = v.\"Z_PK\" AND t.\"Z_OPT\" = v.\"Z_OPT\"",
              [self quoted:table],[assignments componentsJoinedByString:@", "],[tuples componentsJoinedByString:@", "],[names componentsJoinedByString:@", "]];
}

-(NSString *)upsertClauseForColumns:(NSArray *)columns keyColumns:(NSArray *)keyColumns {
   if([columns count]==0)
    return [NSString stringWithFormat:@" ON CONFLICT (%@) DO NOTHING",[keyColumns componentsJoinedByString:@", "]];

   NSMutableArray *assignments=[NSMutableArray array];

   for(NSString *column in columns)
    [assignments addObject:[NSString stringWithFormat:@"%@ = EXCLUDED.%@",column,column]];

   return [NSString stringWithFormat:@" ON CONFLICT (%@) DO UPDATE SET %@",
                                     [keyColumns componentsJoinedByString:@", "],
                                     [assignments componentsJoinedByString:@", "]];
}

/* RETURNING makes this one statement, so two connections cannot hand out
   the same key. */
-(long long)allocatePrimaryKeys:(long long)count forRootEntityID:(long long)entityID error:(NSError **)error {
   NSString        *sql=[NSString stringWithFormat:@"UPDATE \"Z_PRIMARYKEY\" SET \"Z_MAX\" = \"Z_MAX\" + %lld WHERE \"Z_ENT\" = %lld RETURNING \"Z_MAX\"",count,entityID];
   id<CDSQLResult>  result=[self execute:sql parameters:nil error:error];

   if(result==nil || [result rowCount]==0)
    return 0;

   return [result longLongAtRow:0 column:0];
}

-(long long)insertHistoryTransactionWithParameters:(NSArray *)parameters error:(NSError **)error {
   id<CDSQLResult> result=[self execute:@"INSERT INTO \"Z_ATRANSACTION\" (\"ZTIMESTAMP\", \"ZAUTHOR\", \"ZCONTEXTNAME\", \"ZPROCESSID\", \"ZBUNDLEID\")"
       @" VALUES ($1, $2, $3, $4, $5) RETURNING \"Z_PK\"" parameters:parameters error:error];

   if(result==nil || [result rowCount]==0)
    return 0;

   return [result longLongAtRow:0 column:0];
}

-(NSString *)tableExistsSQL {
   return @"SELECT 1 FROM information_schema.tables WHERE table_schema = ANY (current_schemas(false)) AND table_name = $1";
}

-(NSString *)columnsInTableSQL {
   return @"SELECT column_name, data_type, is_generated FROM information_schema.columns"
          @" WHERE table_schema = ANY (current_schemas(false)) AND table_name = $1";
}

-(NSString *)tablesInSchemaSQL {
   return @"SELECT table_name FROM information_schema.tables WHERE table_schema = ANY (current_schemas(false))";
}

-(NSString *)indexesInSchemaSQL {
   return @"SELECT indexname FROM pg_indexes WHERE schemaname = ANY (current_schemas(false))";
}

/* PostgreSQL indexes some of a table's rows as readily as all of them. */
-(BOOL)supportsPartialIndexes {
   return YES;
}

/* A point's R-tree index is a GiST index of the point, which finds the
   points in a box. */
-(NSString *)spatialIndexOfColumns:(NSArray *)columns {
   return [NSString stringWithFormat:@"USING gist (point(%@, %@))",[columns objectAtIndex:0],[columns objectAtIndex:1]];
}

-(NSString *)spatialConditionOfColumns:(NSArray *)columns low:(const double *)low high:(const double *)high {
   return [NSString stringWithFormat:@"point(%@, %@) <@ box(point(%.17g, %.17g), point(%.17g, %.17g))",
                                     [columns objectAtIndex:0],[columns objectAtIndex:1],low[0],low[1],high[0],high[1]];
}

-(BOOL)introspectedColumnIsGenerated:(NSString *)flag {
   return [flag isEqualToString:@"ALWAYS"];
}

-(NSString *)renameColumnSQLForTable:(NSString *)table from:(NSString *)oldName definition:(NSString *)definition {
   NSString *newName=[[definition componentsSeparatedByString:@" "] objectAtIndex:0];

   return [NSString stringWithFormat:@"ALTER TABLE %@ RENAME COLUMN %@ TO %@",[self quoted:table],[self quoted:oldName],newName];
}

-(NSString *)changeColumnTypeSQLForTable:(NSString *)table column:(NSString *)column definition:(NSString *)definition {
   NSArray  *words=[definition componentsSeparatedByString:@" "];
   NSString *type=[[words subarrayWithRange:NSMakeRange(1,[words count]-1)] componentsJoinedByString:@" "];

   return [NSString stringWithFormat:@"ALTER TABLE %@ ALTER COLUMN %@ TYPE %@ USING %@::%@",
                                     [self quoted:table],[self quoted:column],type,[self quoted:column],type];
}

-(NSString *)expression:(NSString *)expression castToColumnType:(NSString *)type {
   return [NSString stringWithFormat:@"%@::%@",expression,type];
}

-(NSString *)dropTableSQLForTable:(NSString *)table {
   return [NSString stringWithFormat:@"DROP TABLE IF EXISTS %@ CASCADE",[self quoted:table]];
}

-(BOOL)dropSchemaWithError:(NSError **)error {
   return [self command:[NSString stringWithFormat:@"DROP SCHEMA IF EXISTS %@ CASCADE",[self quoted:[self schemaName]]] parameters:nil error:error];
}

/* The lock is taken for the transaction, so the COMMIT (or a rollback, or
   the connection dying) gives it back without any unlock of ours. */
-(BOOL)takeCreationLockWithError:(NSError **)error {
   return [self command:[NSString stringWithFormat:@"SELECT pg_advisory_xact_lock(%lld)",[self creationLockKey]] parameters:nil error:error];
}

-(void)releaseCreationLock {
}

/* The wire protocol carries a 16-bit parameter count, so 65535 is the
   hard limit; the margin leaves room for the rest of the statement. */
-(NSUInteger)maximumBoundParameters {
   return 60000;
}

-(BOOL)runsDDLInTransactions {
   return YES;
}

@end
