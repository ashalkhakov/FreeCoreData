/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import <Foundation/Foundation.h>

/* The distance between two points on the Earth, for predicates and sorts
   a store can answer in SQL (#147).

   A point is a composite attribute with a latitude and a longitude element
   (degrees, Double or Float), such as Place.location.  Its distance from a
   point is the function expression

       FUNCTION(location, 'cd_distanceToLatitude:longitude:', 46.52, 6.63)

   in metres, measured with the haversine formula on a sphere of radius
   6 371 008.8 m, the altitude ignored.  It is nil when the point has no
   latitude or longitude, and compares as nil does.

   In memory it is the method below, on the composite's dictionary, which
   Apple's Foundation evaluates as gnustep-base does; this file builds
   against either, so an application on Apple's Core Data compiles it in.
   The SQL stores here recognise the expression and write it as SQL - a
   function of the SQLite store's own, the formula in PostgreSQL, MySQL and
   MariaDB - in a predicate, adding the bounding box of the circle, which an
   index over the two columns serves, and in a dictionary request's
   expression description, which the request can sort by: "the ten
   nearest" is one statement. */

#if defined(GNUSTEP) || defined(__WIN32__)
#import <CoreData/CoreDataExports.h>
#define CD_DISTANCE_EXPORT COREDATA_EXPORT
#else
#define CD_DISTANCE_EXPORT extern
#endif

/* The function's selector name, as the expression has it. */
CD_DISTANCE_EXPORT NSString * const CDDistanceFunctionName;

/* The sphere's radius, in metres: the mean radius of the Earth. */
CD_DISTANCE_EXPORT const double CDDistanceEarthRadius;

/* The distance in metres between two points given in degrees. */
CD_DISTANCE_EXPORT double CDDistanceBetween(double latitude1,double longitude1,double latitude2,double longitude2);

/* The expression for the distance of the point at keyPath - a composite
   with latitude and longitude - from the point given. */
CD_DISTANCE_EXPORT NSExpression *CDDistanceExpression(NSString *keyPath,double latitude,double longitude);

@interface NSDictionary (CDDistance)

/* The distance in metres from the point this dictionary's "latitude" and
   "longitude" give to the one given, or nil when either is missing. */
- (NSNumber *)cd_distanceToLatitude:(NSNumber *)latitude longitude:(NSNumber *)longitude;

@end
