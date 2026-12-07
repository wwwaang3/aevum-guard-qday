// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IAevumGuard} from "../interfaces/IAevumGuard.sol";

/// @title RollingWindowLib
/// @notice Bounded-gas 24-hour sliding spend window using 24 hourly ring-buffer buckets.
/// @dev Guarantees O(1) storage footprint (24 fixed slots) per (owner, agent) pair with zero dynamic
///      arrays or unbounded iteration, preventing fixed-window boundary burst attacks.
library RollingWindowLib {
    uint256 internal constant BUCKET_SECONDS = 1 hours;
    uint256 internal constant WINDOW_HOURS = 24;

    struct HourlyBucket {
        uint64 hourIndex;
        uint192 amount;
    }

    error BucketOverflow();

    /// @notice Computes the active rolling 24-hour spend at `timestamp`.
    function currentSpent(HourlyBucket[24] storage buckets, uint256 timestamp)
        internal
        view
        returns (uint256 total)
    {
        // casting to 'uint64' is safe because timestamp / 3600 fits in 64 bits for billions of years
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 currentHour = uint64(timestamp / BUCKET_SECONDS) + 1;
        for (uint256 i = 0; i < WINDOW_HOURS; ++i) {
            HourlyBucket memory b = buckets[i];
            if (b.hourIndex != 0 && b.hourIndex <= currentHour && (currentHour - b.hourIndex) < WINDOW_HOURS) {
                total += b.amount;
            }
        }
    }

    /// @notice Validates `amount` against `dailyLimit` over the rolling 24h window and records it.
    function recordSpend(
        HourlyBucket[24] storage buckets,
        uint256 timestamp,
        uint256 amount,
        uint256 dailyLimit
    ) internal returns (uint256 newRollingTotal) {
        uint256 rolling = currentSpent(buckets, timestamp);
        if (amount > dailyLimit || rolling > dailyLimit - amount) {
            uint256 attempted =
                rolling > type(uint256).max - amount ? type(uint256).max : rolling + amount;
            revert IAevumGuard.DailyLimitExceeded(attempted, dailyLimit);
        }

        newRollingTotal = rolling + amount;

        // casting to 'uint64' is safe because timestamp / 3600 fits in 64 bits for billions of years
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 currentHour = uint64(timestamp / BUCKET_SECONDS) + 1;
        uint256 idx = uint256(currentHour) % WINDOW_HOURS;
        HourlyBucket storage target = buckets[idx];

        uint256 updatedBucketAmount =
            (target.hourIndex == currentHour) ? uint256(target.amount) + amount : amount;
        if (updatedBucketAmount > type(uint192).max) {
            revert BucketOverflow();
        }

        target.hourIndex = currentHour;
        // casting to 'uint192' is safe because updatedBucketAmount <= type(uint192).max is verified above
        // forge-lint: disable-next-line(unsafe-typecast)
        target.amount = uint192(updatedBucketAmount);
    }
}
