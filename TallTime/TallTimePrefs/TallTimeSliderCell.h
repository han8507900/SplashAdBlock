#pragma once

#import <Preferences/PSTableCell.h>
#import <Preferences/PSSpecifier.h>
#include <math.h>

@protocol TallTimeSliderCellHandler <NSObject>
- (double)talltime_sliderValueForSpecifier:(PSSpecifier *)specifier;
- (void)talltime_setSliderValue:(double)value specifier:(PSSpecifier *)specifier;
@end

@interface TallTimeSliderCell : PSTableCell
@property (nonatomic, weak) id<TallTimeSliderCellHandler> handler;
- (void)talltime_reloadState;
@end
