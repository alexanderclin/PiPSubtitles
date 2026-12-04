#import "PiPCaptionClock.h"
#include <math.h>

@implementation PiPCaptionClock {
    double _player;
    double _playerChangedAt;
    double _renderer;
    double _rendererChangedAt;
    double _disagreedAt;
    double _sampleRate;
    double _sampleInterval;
    BOOL _wasPaused;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _player = _renderer = _disagreedAt = NAN;
    }
    return self;
}

- (double)timeWithPlayer:(double)player renderer:(double)renderer hostTime:(double)now paused:(BOOL)paused {
    BOOL hasPlayer = isfinite(player) && player >= 0;
    BOOL hasRenderer = isfinite(renderer) && renderer >= 0;
    BOOL freshPlayer = hasPlayer && player != _player;
    double interval = now - _playerChangedAt;
    double delta = player - _player;
    BOOL jumped = freshPlayer && isfinite(delta) && (delta < -0.15 || delta > MAX(1.5, 4 * interval + 0.2));
    if (freshPlayer) {
        // Estimate the fallback rate only from successive, moving player samples.
        double rate = interval > 0 ? delta / interval : NAN;
        if (!jumped && !paused && !_wasPaused && interval <= 1.5 && rate >= 0.2 && rate <= 4.5) {
            _sampleRate = rate;
            _sampleInterval = interval;
        } else {
            _sampleRate = 0;
        }
        _player = player;
        _playerChangedAt = now;
    }
    if (!hasPlayer || paused || _wasPaused) _sampleRate = 0;
    if (!hasPlayer) _player = NAN;
    _wasPaused = paused;
    if (!hasRenderer || renderer != _renderer) _rendererChangedAt = now;
    _renderer = hasRenderer ? renderer : NAN;

    double difference = fabs(player - renderer);
    if (!hasRenderer) {
        _usingRenderer = NO;
        _disagreedAt = NAN;
    } else if (hasPlayer && difference <= 0.15) {
        // Both clocks use the same media timeline. Repeated player values between
        // callbacks must not pull captions back from the advancing renderer.
        _usingRenderer = YES;
        _disagreedAt = NAN;
    } else if (freshPlayer && _usingRenderer) {
        BOOL rendererStalled = now - _rendererChangedAt > 0.25;
        if (difference > 0.75 && !isfinite(_disagreedAt)) _disagreedAt = now;
        if (difference <= 0.75) _disagreedAt = NAN;
        if (jumped || rendererStalled || (isfinite(_disagreedAt) && now - _disagreedAt > 0.5)) {
            _usingRenderer = NO;
            _disagreedAt = NAN;
        }
    }
    if (_usingRenderer) return renderer;
    if (!hasPlayer) return NAN;
    // A stalled or buffering player must not advance captions indefinitely.
    return player + _sampleRate * MIN(_sampleInterval, MAX(0, now - _playerChangedAt));
}
@end
