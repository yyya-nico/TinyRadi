#import <Foundation/Foundation.h>

@interface Program : NSObject
@property (copy, nonatomic) NSString *programId, *title, *url, *desc, *info, *pfm, *img, *timeText;
@property (strong, nonatomic) NSDate *from, *to;
@end

@interface Station : NSObject
@property (copy, nonatomic) NSString *stationId, *name;
@property (copy, nonatomic) NSArray *programs;
- (Program *)currentProgramWithDelay:(NSTimeInterval)delay;
@end

/// Port of the API class in src/main.ts. Completion blocks run on the main thread.
@interface API : NSObject
@property (copy, nonatomic, readonly) NSString *areaId, *areaName;
- (void)authorize:(void (^)(NSError *error))done;
- (void)nowPrograms:(void (^)(NSArray *stations, NSError *error))done;
/// Resolves to a media playlist, which needs no auth header. Play it through StreamProxy.
- (void)streamForStation:(NSString *)stationId attempt:(NSUInteger)attempt
                    done:(void (^)(NSURL *url, NSError *error))done;
@end
