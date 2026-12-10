#include "GPUTemperature.h"

#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef struct {
    uint32_t size;
    uint32_t type;
    uint8_t attributes;
} SMCKeyInfo;

typedef struct {
    uint32_t key;
    uint8_t reserved[24];
    SMCKeyInfo info;
    uint8_t result;
    uint8_t status;
    uint8_t command;
    uint32_t data;
    uint8_t bytes[32];
} SMCMessage;

_Static_assert(sizeof(SMCMessage) == 80, "Unexpected AppleSMC request size");
_Static_assert(offsetof(SMCMessage, command) == 42 && offsetof(SMCMessage, bytes) == 48,
               "Unexpected AppleSMC request layout");

enum {
    smcDispatch = 2,
    smcReadKey = 5,
    smcGetKeyInfo = 9,
};

static uint32_t identifier(const char *text) {
    return ((uint32_t)(uint8_t)text[0] << 24) | ((uint32_t)(uint8_t)text[1] << 16)
         | ((uint32_t)(uint8_t)text[2] << 8) | (uint8_t)text[3];
}

static int readMessage(io_connect_t connection, const SMCMessage *input, SMCMessage *output) {
    size_t size = sizeof(*output);
    return IOConnectCallStructMethod(connection, smcDispatch, input, sizeof(*input), output, &size) == KERN_SUCCESS
           && size == sizeof(*output) && output->result == 0;
}

static double readSensor(io_connect_t connection, const char *name) {
    SMCMessage input = { .key = identifier(name), .command = smcGetKeyInfo };
    SMCMessage output = {0};
    if (!readMessage(connection, &input, &output)) return NAN;
    input.info = output.info;
    if (input.info.type != identifier("flt ") || input.info.size != sizeof(float)) return NAN;

    input.command = smcReadKey;
    if (!readMessage(connection, &input, &output)) return NAN;
    float celsius;
    memcpy(&celsius, output.bytes, sizeof(celsius));
    return celsius;
}

double mfcReadGPUTemperature(void) {
    // GPU thermal zones verified on the M4 Max. Missing keys are ignored.
    static const char *const sensors[] = {
        "Tg1U", "Tg1k", "Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k",
    };
    io_service_t service = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return NAN;
    io_connect_t connection = IO_OBJECT_NULL;
    kern_return_t result = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    if (result != KERN_SUCCESS) return NAN;

    double hottest = NAN;
    for (size_t index = 0; index < sizeof(sensors) / sizeof(sensors[0]); ++index) {
        double celsius = readSensor(connection, sensors[index]);
        if (isfinite(celsius) && celsius > 0 && celsius < 150 && (isnan(hottest) || celsius > hottest)) {
            hottest = celsius;
        }
    }
    IOServiceClose(connection);
    return hottest;
}
