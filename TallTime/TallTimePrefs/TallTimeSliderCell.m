#import "TallTimeSliderCell.h"
#import <UIKit/UIKit.h>

@interface TallTimeSliderCell () <UITextFieldDelegate>
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UITextField *valueField;
@property (nonatomic, assign) BOOL committing;
@end

@implementation TallTimeSliderCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier
                    specifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:identifier specifier:specifier];
    if (self) {
        _slider = [[UISlider alloc] initWithFrame:CGRectZero];
        [_slider addTarget:self action:@selector(talltime_sliderMoved:)
          forControlEvents:UIControlEventValueChanged];
        [_slider addTarget:self action:@selector(talltime_sliderCommitted:)
          forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [self.contentView addSubview:_slider];

        // v0.0.18：数值从只读标签改成可编辑输入框（数字键盘 + 完成键），
        // 直接敲数字即可精确设定，回车/失焦后夹到 min~max 并同步滑块。
        _valueField = [[UITextField alloc] initWithFrame:CGRectZero];
        _valueField.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightRegular];
        _valueField.textColor = [UIColor secondaryLabelColor];
        _valueField.textAlignment = NSTextAlignmentRight;
        _valueField.borderStyle = UITextBorderStyleNone;
        _valueField.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
        _valueField.returnKeyType = UIReturnKeyDone;
        _valueField.autocorrectionType = UITextAutocorrectionTypeNo;
        _valueField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        _valueField.clearButtonMode = UITextFieldViewModeNever;
        _valueField.delegate = self;
        _valueField.placeholder = @"--";
        [_valueField addTarget:self action:@selector(talltime_fieldEditingEnded:)
              forControlEvents:UIControlEventEditingDidEnd];
        [self.contentView addSubview:_valueField];

        self.textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        [self talltime_reloadState];
    }
    return self;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    [self talltime_reloadState];
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.handler = nil;
    [self.valueField resignFirstResponder];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.contentView.bounds);
    CGFloat height = CGRectGetHeight(self.contentView.bounds);
    CGFloat available = MAX(0.0, width - 32.0);
    CGFloat valueWidth = MIN(62.0, available * 0.30);
    CGFloat titleWidth = MIN(104.0, available * 0.30);
    CGFloat sliderX = 16.0 + titleWidth + 8.0;
    CGFloat valueX = MAX(sliderX, width - 16.0 - valueWidth);
    self.textLabel.frame = CGRectMake(16.0, 0, titleWidth, height);
    self.slider.frame = CGRectMake(sliderX, MAX(0.0, (height - 31.0) / 2.0),
                                  MAX(0.0, valueX - 8.0 - sliderX), 31.0);
    self.valueField.frame = CGRectMake(valueX, 0, valueWidth, height);
}

- (void)talltime_reloadState {
    self.textLabel.text = self.specifier.name ?: @"";
    self.slider.accessibilityLabel = self.textLabel.text;
    self.valueField.accessibilityLabel = self.textLabel.text;
    double minimum = [[self.specifier propertyForKey:@"min"] doubleValue];
    double maximum = [[self.specifier propertyForKey:@"max"] doubleValue];
    if (!isfinite(minimum)) minimum = 0.0;
    if (!isfinite(maximum) || maximum <= minimum) maximum = minimum + 1.0;
    self.slider.minimumValue = minimum;
    self.slider.maximumValue = maximum;
    id initial = [self.specifier propertyForKey:@"default"];
    double value = self.handler ? [self.handler talltime_sliderValueForSpecifier:self.specifier]
                               : [initial doubleValue];
    if (!isfinite(value)) value = minimum;
    self.slider.value = fmax(minimum, fmin(maximum, value));
    [self talltime_updateLabel];
}

- (NSString *)talltime_valueStringForValue:(double)value includeUnit:(BOOL)includeUnit {
    NSString *unit = [self.specifier propertyForKey:@"unit"] ?: @"x";
    NSString *number;
    if ([unit isEqualToString:@"pt"]) {
        number = [NSString stringWithFormat:@"%.0f", value];
    } else {
        number = [NSString stringWithFormat:@"%.1f", value];
    }
    return includeUnit ? [number stringByAppendingString:unit] : number;
}

- (void)talltime_updateLabel {
    // 正在输入时不要覆盖用户敲的内容。
    if (self.valueField.isFirstResponder) return;
    NSString *text = [self talltime_valueStringForValue:self.slider.value includeUnit:YES];
    self.valueField.text = text;
    self.slider.accessibilityValue = text;
}

- (void)talltime_sliderMoved:(UISlider *)sender {
    [self talltime_updateLabel];
    // VoiceOver adjustments do not necessarily emit touch-up events.
    if (UIAccessibilityIsVoiceOverRunning()) {
        [self talltime_sliderCommitted:sender];
    }
}

- (void)talltime_sliderCommitted:(UISlider *)sender {
    [self talltime_updateLabel];
    [self.handler talltime_setSliderValue:sender.value specifier:self.specifier];
}

#pragma mark - 数值输入

- (void)textFieldDidBeginEditing:(UITextField *)textField {
    // 进入编辑时去掉单位后缀并全选，方便直接覆盖输入。
    textField.text = [self talltime_valueStringForValue:self.slider.value includeUnit:NO];
    [textField performSelector:@selector(selectAll:) withObject:nil afterDelay:0.05];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self talltime_commitTypedValue];
    return YES;
}

- (void)talltime_fieldEditingEnded:(UITextField *)textField {
    [self talltime_commitTypedValue];
}

- (void)talltime_commitTypedValue {
    if (self.committing) return;
    self.committing = YES;
    UITextField *field = self.valueField;
    NSString *raw = field.text ?: @"";
    // 允许连单位一起输入/粘贴（如 "3.4x"、"-18pt"）。
    NSScanner *scanner = [NSScanner scannerWithString:raw];
    double typed = 0.0;
    BOOL ok = [scanner scanDouble:&typed];
    double minimum = self.slider.minimumValue;
    double maximum = self.slider.maximumValue;
    double value = (ok && isfinite(typed)) ? typed : self.slider.value;
    if (value < minimum) value = minimum;
    if (value > maximum) value = maximum;
    BOOL changed = fabs(value - self.slider.value) > 0.0001;
    self.slider.value = value;
    [field resignFirstResponder];
    [self talltime_updateLabel];
    if (changed || !ok) {
        [self.handler talltime_setSliderValue:value specifier:self.specifier];
    }
    self.committing = NO;
}

@end
