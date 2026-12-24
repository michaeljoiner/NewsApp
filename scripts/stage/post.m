#import <Foundation/Foundation.h>
int main(int c, char **v) { @autoreleasepool {
  [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@"com.example.newsapp.stage.com.example.newsapp.runcheck13" object:@(v[1]) userInfo:nil deliverImmediately:YES];
  [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
} return 0; }
