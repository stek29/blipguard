// Private IOKit power-management SPI (from IOPMLibPrivate.h). Same calls Fermata uses.
// Setting kIOPMSleepDisabledKey ("SleepDisabled") requires root; it is what
// `pmset disablesleep 1` toggles, and it is the only switch that stops lid-close sleep on battery.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOReturn.h>

IOReturn IOPMSetSystemPowerSetting(CFStringRef key, CFTypeRef value);
CFDictionaryRef _Nullable IOPMCopySystemPowerSettings(void) CF_RETURNS_RETAINED;

// Active power-management preferences per power source ("AC Power" → "System Sleep Timer", minutes).
CFDictionaryRef _Nullable IOPMCopyActivePMPreferences(void) CF_RETURNS_RETAINED;
