/* This file is part of the CoreData framework port for GNUstep.
   Original file — not derived from Cocotron.

   Copyright (c) 2026 the GNUstep CoreData port contributors.
   Released under the MIT license.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. */
#import "CDDistance.h"
#include <math.h>

NSString * const CDDistanceFunctionName=@"cd_distanceToLatitude:longitude:";
const double CDDistanceEarthRadius=6371008.8;

double CDDistanceBetween(double latitude1,double longitude1,double latitude2,double longitude2){
   double radians=M_PI/180.0;
   double phi1=latitude1*radians,phi2=latitude2*radians;
   double halfLatitude=sin((phi2-phi1)/2.0);
   double halfLongitude=sin((longitude2-longitude1)*radians/2.0);
   double a=halfLatitude*halfLatitude+cos(phi1)*cos(phi2)*halfLongitude*halfLongitude;

   /* Rounding can carry a past 1 for points opposite each other. */
   return 2.0*CDDistanceEarthRadius*asin(sqrt(fmin(1.0,a)));
}

NSExpression *CDDistanceExpression(NSString *keyPath,double latitude,double longitude){
   return [NSExpression expressionForFunction:[NSExpression expressionForKeyPath:keyPath]
                                 selectorName:CDDistanceFunctionName
                                    arguments:[NSArray arrayWithObjects:
                                                [NSExpression expressionForConstantValue:[NSNumber numberWithDouble:latitude]],
                                                [NSExpression expressionForConstantValue:[NSNumber numberWithDouble:longitude]],nil]];
}

@implementation NSDictionary (CDDistance)

-(NSNumber *)cd_distanceToLatitude:(NSNumber *)latitude longitude:(NSNumber *)longitude {
   id ownLatitude=[self objectForKey:@"latitude"];
   id ownLongitude=[self objectForKey:@"longitude"];

   if(![ownLatitude isKindOfClass:[NSNumber class]] || ![ownLongitude isKindOfClass:[NSNumber class]] ||
      ![latitude isKindOfClass:[NSNumber class]] || ![longitude isKindOfClass:[NSNumber class]])
    return nil;

   return [NSNumber numberWithDouble:CDDistanceBetween([ownLatitude doubleValue],[ownLongitude doubleValue],
                                                       [latitude doubleValue],[longitude doubleValue])];
}

@end
