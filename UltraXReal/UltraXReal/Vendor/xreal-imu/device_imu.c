//
// Created by thejackimonster on 30.03.23.
//
// Copyright (c) 2023-2024 thejackimonster. All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.
//

#include "device_imu.h"
#include "device.h"
#include "wchar.h"

#include "FusionAxes.h"
#include "FusionMath.h"
#include <float.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "Fusion.h"

#include <libkern/OSByteOrder.h>
#include <machine/endian.h>

#include "hidapi.h"

#include "crc32.h"
#include "hid_ids.h"

#define GRAVITY_G (9.806f)

#ifndef htole16
#define htole16(x) OSSwapHostToLittleInt16(x)
#endif

#ifndef htole32
#define htole32(x) OSSwapHostToLittleInt32(x)
#endif

#ifndef htole64
#define htole64(x) OSSwapHostToLittleInt64(x)
#endif

#ifndef le16toh
#define le16toh(x) OSSwapLittleToHostInt16(x)
#endif

#ifndef le32toh
#define le32toh(x) OSSwapLittleToHostInt32(x)
#endif

#ifndef le64toh
#define le64toh(x) OSSwapLittleToHostInt64(x)
#endif

#ifndef NDEBUG
#define device_imu_error(msg) fprintf(stderr, "ERROR: %s\n", msg)
#else
#define device_imu_error(msg) (0)
#endif

struct device_imu_calibration_t
{
	FusionMatrix gyroscopeMisalignment;
	FusionVector gyroscopeSensitivity;
	FusionVector gyroscopeOffset;

	FusionMatrix accelerometerMisalignment;
	FusionVector accelerometerSensitivity;
	FusionVector accelerometerOffset;

	FusionMatrix magnetometerMisalignment;
	FusionVector magnetometerSensitivity;
	FusionVector magnetometerOffset;

	FusionMatrix softIronMatrix;
	FusionVector hardIronOffset;

	FusionQuaternion noises;
};

#define MAX_PACKET_SIZE 64

static bool send_payload(device_imu_type *device, uint8_t size, const uint8_t *payload)
{
	int payload_size = size;
	if (payload_size > MAX_PACKET_SIZE)
	{
		payload_size = MAX_PACKET_SIZE;
	}

	int transferred = hid_write(device->handle, payload, payload_size);

	if (transferred != payload_size)
	{
		device_imu_error("Sending payload failed");
		return false;
	}

	return (transferred == size);
}

static bool recv_payload(device_imu_type *device, uint8_t size, uint8_t *payload)
{
	int payload_size = size;
	if (payload_size > MAX_PACKET_SIZE)
	{
		payload_size = MAX_PACKET_SIZE;
	}

	int transferred = hid_read(device->handle, payload, payload_size);

	if (transferred >= payload_size)
	{
		transferred = payload_size;
	}

	if (transferred == 0)
	{
		return false;
	}

	if (transferred != payload_size)
	{
		device_imu_error("Receiving payload failed");
		return false;
	}

	return (transferred == size);
}

struct __attribute__((__packed__)) device_imu_payload_packet_t
{
	uint8_t head;
	uint32_t checksum;
	uint16_t length;
	uint8_t msgid;
	uint8_t data[56];
};

typedef struct device_imu_payload_packet_t device_imu_payload_packet_type;

static bool send_payload_msg(device_imu_type *device, uint8_t msgid, uint8_t len, const uint8_t *data)
{
	static device_imu_payload_packet_type packet;

	const uint16_t packet_len = 3 + len;
	const uint16_t payload_len = 5 + packet_len;

	packet.head = 0xAA;
	packet.length = htole16(packet_len);
	packet.msgid = msgid;

	memcpy(packet.data, data, len);
	packet.checksum = htole32(
			crc32_checksum(
					(const uint8_t *)(&packet.length),
					packet.length));

	return send_payload(device, payload_len, (uint8_t *)(&packet));
}

static bool send_payload_msg_signal(device_imu_type *device, uint8_t msgid, uint8_t signal)
{
	return send_payload_msg(device, msgid, 1, &signal);
}

static bool recv_payload_msg(device_imu_type *device, uint8_t msgid, uint8_t len, uint8_t *data)
{
	static device_imu_payload_packet_type packet;

	packet.head = 0;
	packet.length = 0;
	packet.msgid = 0;

	const uint16_t packet_len = 3 + len;
	const uint16_t payload_len = 5 + packet_len;

	if (!recv_payload(device, payload_len, (uint8_t *)(&packet)))
	{
		return false;
	}

	if (packet.msgid != msgid)
	{
		return false;
	}

	memcpy(data, packet.data, len);
	return true;
}

#define MAX_CALIBRATION_SIZE (1024 * 1024)

// Minimal replacement for json-c: reads the three numbers of `key: [x, y, z]`.
static bool parse_json_vector(const char *json, const char *key, FusionVector *out)
{
	const char *p = strstr(json, key);
	if (!p)
	{
		return false;
	}

	p += strlen(key);
	p += strspn(p, " \t\r\n:");
	if (*p != '[')
	{
		return false;
	}
	p++;

	FusionVector result;
	for (int i = 0; i < 3; i++)
	{
		char *end;
		result.array[i] = strtof(p, &end);
		if (end == p || !isfinite(result.array[i]))
		{
			return false;
		}
		p = end + strspn(end, " \t\r\n,");
	}

	*out = result;
	return true;
}

// Drop samples still queued after stopping the stream, they would be mistaken for replies.
static void drain_stream(device_imu_type *device)
{
	uint8_t discard[MAX_PACKET_SIZE];
	for (int i = 0; i < 2000 && hid_read_timeout(device->handle, discard, sizeof(discard), 50) > 0; i++)
	{
	}
}

device_imu_error_type device_imu_open(device_imu_type *device, device_imu_event_callback callback)
{
	if (!device)
	{
		device_imu_error("No device");
		return DEVICE_IMU_ERROR_NO_DEVICE;
	}

	memset(device, 0, sizeof(device_imu_type));
	device->vendor_id = xreal_vendor_id;
	device->product_id = 0;
	device->callback = callback;

	if (!device_init())
	{
		device_imu_error("Not initialized");
		return DEVICE_IMU_ERROR_NOT_INITIALIZED;
	}

	struct hid_device_info *info = hid_enumerate(
			device->vendor_id,
			device->product_id);

	struct hid_device_info *it = info;
	while (it)
	{
		int interface_id = xreal_imu_interface_id(it->product_id);
		if (interface_id != -1 && it->interface_number == interface_id)
		{
			device->product_id = it->product_id;
			device->handle = hid_open_path(it->path);

			if (device->handle != NULL)
			{
				wchar_t serial_number[256];
				int result = hid_get_serial_number_string(device->handle, serial_number, 256);
				if (result == 0)
				{
					size_t needed_size = wcstombs(NULL, serial_number, 0);
					device->serial_number = malloc(needed_size + 1);
					if (device->serial_number != NULL)
					{
						wcstombs(device->serial_number, serial_number, needed_size + 1);
#ifndef NDEBUG
						printf("Found IMU device with product_id 0x%x, interface %d, serial number %s\n",
									 device->product_id, interface_id, device->serial_number);
#endif
					}
				}
				else
				{
					device_imu_error("Failed to retrieve serial number");
				}
			}

			break;
		}

		it = it->next;
	}

	hid_free_enumeration(info);

	if (!device->handle)
	{
		device_imu_error("No handle");
		return DEVICE_IMU_ERROR_NO_HANDLE;
	}

	if (!send_payload_msg_signal(device, DEVICE_IMU_MSG_START_IMU_DATA, 0x0))
	{
		device_imu_error("Failed sending payload to stop imu data stream");
		return DEVICE_IMU_ERROR_PAYLOAD_FAILED;
	}

	drain_stream(device);

	if (!send_payload_msg(device, DEVICE_IMU_MSG_GET_STATIC_ID, 0, NULL))
	{
		device_imu_error("Failed sending payload to get static id");
		return DEVICE_IMU_ERROR_PAYLOAD_FAILED;
	}

	uint32_t static_id = 0;
	if (recv_payload_msg(device, DEVICE_IMU_MSG_GET_STATIC_ID, 4, (uint8_t *)&static_id))
	{
		device->static_id = static_id;
	}
	else
	{
		device->static_id = 0x20220101;
	}

	device->calibration = malloc(sizeof(device_imu_calibration_type));
	device_imu_reset_calibration(device);

	if (!send_payload_msg(device, DEVICE_IMU_MSG_GET_CAL_DATA_LENGTH, 0, NULL))
	{
		device_imu_error("Failed sending payload to get calibration data length");
		return DEVICE_IMU_ERROR_PAYLOAD_FAILED;
	}

	// Read the factory calibration (JSON). Only the sensor biases are used. The
	// gyroscope bias is up to about one degree per second, depending on the axis.
	uint32_t calibration_len = 0;
	if (recv_payload_msg(device, DEVICE_IMU_MSG_GET_CAL_DATA_LENGTH, 4, (uint8_t *)&calibration_len) &&
			calibration_len > 0 && calibration_len <= MAX_CALIBRATION_SIZE)
	{
		char *json = calloc(1, calibration_len + 1);
		uint32_t position = 0;
		while (json && position < calibration_len)
		{
			const uint32_t remaining = (calibration_len - position);

			if (!send_payload_msg(device, DEVICE_IMU_MSG_CAL_DATA_GET_NEXT_SEGMENT, 0, NULL))
			{
				break;
			}

			const uint8_t next = (remaining > 56 ? 56 : remaining);

			if (!recv_payload_msg(device, DEVICE_IMU_MSG_CAL_DATA_GET_NEXT_SEGMENT, next, (uint8_t *)json + position))
			{
				break;
			}

			position += next;
		}

		if (json && position == calibration_len && device->calibration)
		{
			if (!parse_json_vector(json, "\"gyro_bias\"", &device->calibration->gyroscopeOffset))
			{
				device_imu_error("No gyroscope bias in calibration data");
			}
			if (!parse_json_vector(json, "\"accel_bias\"", &device->calibration->accelerometerOffset))
			{
				device_imu_error("No accelerometer bias in calibration data");
			}
			// The display data in it is read by the app
			device->calibration_json = strdup(json);
		}
		else
		{
			device_imu_error("Failed reading calibration data");
		}
		free(json);
	}
	else
	{
		device_imu_error("Failed reading calibration data length");
	}

	if (!send_payload_msg_signal(device, DEVICE_IMU_MSG_START_IMU_DATA, 0x1))
	{
		device_imu_error("Failed sending payload to start imu data stream");
		return DEVICE_IMU_ERROR_PAYLOAD_FAILED;
	}

	const uint32_t SAMPLE_RATE = 1000;

	device->ahrs = malloc(sizeof(FusionAhrs));

	FusionAhrsInitialise((FusionAhrs *)device->ahrs);

	const FusionAhrsSettings settings = {
			.convention = FusionConventionNed,
			// Low, because the gyroscope bias is calibrated: a higher gain turns head
			// accelerations into visible wobble of pitch and roll
			.gain = 0.1f,
			// Recovers the orientation after the sensor was overdriven by a jolt
			.gyroscopeRange = 2000.0f,
			.accelerationRejection = 10.0f,
			.magneticRejection = 20.0f,
			.recoveryTriggerPeriod = 5 * SAMPLE_RATE, /* 5 seconds */
	};

	FusionAhrsSetSettings((FusionAhrs *)device->ahrs, &settings);
	return DEVICE_IMU_ERROR_NO_ERROR;
}

device_imu_error_type device_imu_reset_calibration(device_imu_type *device)
{
	if (!device)
	{
		device_imu_error("No device");
		return DEVICE_IMU_ERROR_NO_DEVICE;
	}

	if (!device->calibration)
	{
		device_imu_error("Not allocated");
		return DEVICE_IMU_ERROR_NO_ALLOCATION;
	}

	device->calibration->gyroscopeMisalignment = FUSION_IDENTITY_MATRIX;
	device->calibration->gyroscopeSensitivity = FUSION_VECTOR_ONES;
	device->calibration->gyroscopeOffset = FUSION_VECTOR_ZERO;

	device->calibration->accelerometerMisalignment = FUSION_IDENTITY_MATRIX;
	device->calibration->accelerometerSensitivity = FUSION_VECTOR_ONES;
	device->calibration->accelerometerOffset = FUSION_VECTOR_ZERO;

	device->calibration->magnetometerMisalignment = FUSION_IDENTITY_MATRIX;
	device->calibration->magnetometerSensitivity = FUSION_VECTOR_ONES;
	device->calibration->magnetometerOffset = FUSION_VECTOR_ZERO;

	device->calibration->softIronMatrix = FUSION_IDENTITY_MATRIX;
	device->calibration->hardIronOffset = FUSION_VECTOR_ZERO;

	device->calibration->noises = FUSION_IDENTITY_QUATERNION;
	device->calibration->noises.element.w = 0.0f;

	return DEVICE_IMU_ERROR_NO_ERROR;
}

device_imu_error_type device_imu_load_calibration(device_imu_type *device, const char *path)
{
	if (!device)
	{
		device_imu_error("No device");
		return DEVICE_IMU_ERROR_NO_DEVICE;
	}

	if (!device->calibration)
	{
		device_imu_error("Not allocated");
		return DEVICE_IMU_ERROR_NO_ALLOCATION;
	}

	FILE *file = fopen(path, "rb");
	if (!file)
	{
		device_imu_error("No file opened");
		return DEVICE_IMU_ERROR_FILE_NOT_OPEN;
	}

	device_imu_error_type result = DEVICE_IMU_ERROR_NO_ERROR;

	size_t count;
	count = fread(device->calibration, 1, sizeof(device_imu_calibration_type), file);

	if (sizeof(device_imu_calibration_type) != count)
	{
		device_imu_error("Not fully loaded");
		result = DEVICE_IMU_ERROR_LOADING_FAILED;
	}

	if (0 != fclose(file))
	{
		device_imu_error("No file closed");
		return DEVICE_IMU_ERROR_FILE_NOT_CLOSED;
	}

	return result;
}

device_imu_error_type device_imu_save_calibration(device_imu_type *device, const char *path)
{
	if (!device)
	{
		device_imu_error("No device");
		return DEVICE_IMU_ERROR_NO_DEVICE;
	}

	if (!device->calibration)
	{
		device_imu_error("Not allocated");
		return DEVICE_IMU_ERROR_NO_ALLOCATION;
	}

	FILE *file = fopen(path, "wb");
	if (!file)
	{
		device_imu_error("No file opened");
		return DEVICE_IMU_ERROR_FILE_NOT_OPEN;
	}

	device_imu_error_type result = DEVICE_IMU_ERROR_NO_ERROR;

	size_t count;
	count = fwrite(device->calibration, 1, sizeof(device_imu_calibration_type), file);

	if (sizeof(device_imu_calibration_type) != count)
	{
		device_imu_error("Not fully saved");
		result = DEVICE_IMU_ERROR_SAVING_FAILED;
	}

	if (0 != fclose(file))
	{
		device_imu_error("No file closed");
		return DEVICE_IMU_ERROR_FILE_NOT_CLOSED;
	}

	return result;
}

static void device_imu_callback(device_imu_type *device,
																uint64_t timestamp,
																device_imu_event_type event)
{
	if (!device->callback)
	{
		return;
	}

	device->callback(timestamp, event, device->ahrs);
}

static int32_t pack32bit_signed(const uint8_t *data)
{
	uint32_t unsigned_value = (data[0]) | (data[1] << 8) | (data[2] << 16) | (data[3] << 24);
	return ((int32_t)unsigned_value);
}

static int32_t pack24bit_signed(const uint8_t *data)
{
	uint32_t unsigned_value = (data[0]) | (data[1] << 8) | (data[2] << 16);
	if ((data[2] & 0x80) != 0)
		unsigned_value |= (0xFF << 24);
	return ((int32_t)unsigned_value);
}

static int16_t pack16bit_signed(const uint8_t *data)
{
	uint16_t unsigned_value = (data[1] << 8) | (data[0]);
	return (int16_t)unsigned_value;
}

static int32_t pack32bit_signed_swap(const uint8_t *data)
{
	uint32_t unsigned_value = (data[0] << 24) | (data[1] << 16) | (data[2] << 8) | (data[3]);
	return ((int32_t)unsigned_value);
}

static int16_t pack16bit_signed_swap(const uint8_t *data)
{
	uint16_t unsigned_value = (data[0] << 8) | (data[1]);
	return (int16_t)unsigned_value;
}

static int16_t pack16bit_signed_bizarre(const uint8_t *data)
{
	uint16_t unsigned_value = (data[0]) | ((data[1] ^ 0x80) << 8);
	return (int16_t)unsigned_value;
}

static void readIMU_from_packet(const device_imu_packet_type *packet,
																FusionVector *gyroscope,
																FusionVector *accelerometer,
																FusionVector *magnetometer)
{
	int32_t vel_m = pack16bit_signed(packet->angular_multiplier);
	int32_t vel_d = pack32bit_signed(packet->angular_divisor);

	int32_t vel_x = pack24bit_signed(packet->angular_velocity_x);
	int32_t vel_y = pack24bit_signed(packet->angular_velocity_y);
	int32_t vel_z = pack24bit_signed(packet->angular_velocity_z);

	gyroscope->axis.x = (float)vel_x * (float)vel_m / (float)vel_d;
	gyroscope->axis.y = (float)vel_y * (float)vel_m / (float)vel_d;
	gyroscope->axis.z = (float)vel_z * (float)vel_m / (float)vel_d;

	int32_t accel_m = pack16bit_signed(packet->acceleration_multiplier);
	int32_t accel_d = pack32bit_signed(packet->acceleration_divisor);

	int32_t accel_x = pack24bit_signed(packet->acceleration_x);
	int32_t accel_y = pack24bit_signed(packet->acceleration_y);
	int32_t accel_z = pack24bit_signed(packet->acceleration_z);

	accelerometer->axis.x = (float)accel_x * (float)accel_m / (float)accel_d;
	accelerometer->axis.y = (float)accel_y * (float)accel_m / (float)accel_d;
	accelerometer->axis.z = (float)accel_z * (float)accel_m / (float)accel_d;

	int32_t magnet_m = pack16bit_signed_swap(packet->magnetic_multiplier);
	int32_t magnet_d = pack32bit_signed_swap(packet->magnetic_divisor);

	int16_t magnet_x = pack16bit_signed_bizarre(packet->magnetic_x);
	int16_t magnet_y = pack16bit_signed_bizarre(packet->magnetic_y);
	int16_t magnet_z = pack16bit_signed_bizarre(packet->magnetic_z);

	magnetometer->axis.x = (float)magnet_x * (float)magnet_m / (float)magnet_d;
	magnetometer->axis.y = (float)magnet_y * (float)magnet_m / (float)magnet_d;
	magnetometer->axis.z = (float)magnet_z * (float)magnet_m / (float)magnet_d;
}

#define min(x, y) ((x) < (y) ? (x) : (y))
#define max(x, y) ((x) > (y) ? (x) : (y))

static void pre_biased_coordinate_system(FusionVector *v)
{
	*v = FusionAxesSwap(*v, FusionAxesAlignmentNXNZNY);
}

static void post_biased_coordinate_system(const FusionVector *v, FusionVector *res)
{
	*res = FusionAxesSwap(*v, FusionAxesAlignmentPZPXPY);
}

static void iterate_iron_offset_estimation(const FusionVector *magnetometer, FusionMatrix *softIronMatrix, FusionVector *hardIronOffset)
{
	static FusionVector max = {FLT_MIN, FLT_MIN, FLT_MIN};
	static FusionVector min = {FLT_MAX, FLT_MAX, FLT_MAX};

	for (int i = 0; i < 3; i++)
	{
		max.array[i] = max(max.array[i], magnetometer->array[i]);
		min.array[i] = min(min.array[i], magnetometer->array[i]);
	}

	const float mx = (max.axis.x - min.axis.x) / 2.0f;
	const float my = (max.axis.y - min.axis.y) / 2.0f;
	const float mz = (max.axis.z - min.axis.z) / 2.0f;

	const float cx = (min.axis.x + max.axis.x) / 2.0f;
	const float cy = (min.axis.y + max.axis.y) / 2.0f;
	const float cz = (min.axis.z + max.axis.z) / 2.0f;

	memset(softIronMatrix, 0, sizeof(*softIronMatrix));

	softIronMatrix->element.xx = 1.0f / mx;
	softIronMatrix->element.yy = 1.0f / my;
	softIronMatrix->element.zz = 1.0f / mz;

	hardIronOffset->axis.x = cx;
	hardIronOffset->axis.y = cy;
	hardIronOffset->axis.z = cz;
}

static void apply_calibration(const device_imu_type *device,
															FusionVector *gyroscope,
															FusionVector *accelerometer,
															FusionVector *magnetometer)
{
	FusionMatrix gyroscopeMisalignment;
	FusionVector gyroscopeSensitivity;
	FusionVector gyroscopeOffset;

	FusionMatrix accelerometerMisalignment;
	FusionVector accelerometerSensitivity;
	FusionVector accelerometerOffset;

	FusionMatrix magnetometerMisalignment;
	FusionVector magnetometerSensitivity;
	FusionVector magnetometerOffset;

	FusionMatrix softIronMatrix;
	FusionVector hardIronOffset;

	if (device->calibration)
	{
		gyroscopeMisalignment = device->calibration->gyroscopeMisalignment;
		gyroscopeSensitivity = device->calibration->gyroscopeSensitivity;
		gyroscopeOffset = device->calibration->gyroscopeOffset;

		accelerometerMisalignment = device->calibration->accelerometerMisalignment;
		accelerometerSensitivity = device->calibration->accelerometerSensitivity;
		accelerometerOffset = device->calibration->accelerometerOffset;

		magnetometerMisalignment = device->calibration->magnetometerMisalignment;
		magnetometerSensitivity = device->calibration->magnetometerSensitivity;
		magnetometerOffset = device->calibration->magnetometerOffset;

		softIronMatrix = device->calibration->softIronMatrix;
		hardIronOffset = device->calibration->hardIronOffset;
	}
	else
	{
		gyroscopeMisalignment = FUSION_IDENTITY_MATRIX;
		gyroscopeSensitivity = FUSION_VECTOR_ONES;
		gyroscopeOffset = FUSION_VECTOR_ZERO;

		accelerometerMisalignment = FUSION_IDENTITY_MATRIX;
		accelerometerSensitivity = FUSION_VECTOR_ONES;
		accelerometerOffset = FUSION_VECTOR_ZERO;

		magnetometerMisalignment = FUSION_IDENTITY_MATRIX;
		magnetometerSensitivity = FUSION_VECTOR_ONES;
		magnetometerOffset = FUSION_VECTOR_ZERO;

		softIronMatrix = FUSION_IDENTITY_MATRIX;
		hardIronOffset = FUSION_VECTOR_ZERO;
	}

	gyroscopeOffset = FusionVectorMultiplyScalar(
			gyroscopeOffset,
			FusionRadiansToDegrees(1.0f));

	accelerometerOffset = FusionVectorMultiplyScalar(
			accelerometerOffset,
			1.0f / GRAVITY_G);

	FusionVector g = *gyroscope;
	FusionVector a = *accelerometer;
	FusionVector m = *magnetometer;

	pre_biased_coordinate_system(&g);
	pre_biased_coordinate_system(&a);
	pre_biased_coordinate_system(&m);

	g = FusionCalibrationInertial(
			g,
			gyroscopeMisalignment,
			gyroscopeSensitivity,
			gyroscopeOffset);

	a = FusionCalibrationInertial(
			a,
			accelerometerMisalignment,
			accelerometerSensitivity,
			accelerometerOffset);

	m = FusionCalibrationInertial(
			m,
			magnetometerMisalignment,
			magnetometerSensitivity,
			magnetometerOffset);

	iterate_iron_offset_estimation(
			&m,
			&softIronMatrix,
			&hardIronOffset);

	if (device->calibration)
	{
		device->calibration->softIronMatrix = softIronMatrix;
		device->calibration->hardIronOffset = hardIronOffset;
	}

	m = FusionCalibrationMagnetic(
			m,
			softIronMatrix,
			hardIronOffset);

	post_biased_coordinate_system(&g, gyroscope);
	post_biased_coordinate_system(&a, accelerometer);
	post_biased_coordinate_system(&m, magnetometer);
}

device_imu_error_type device_imu_clear(device_imu_type *device)
{
	return device_imu_read(device, 10);
}

device_imu_error_type device_imu_calibrate(device_imu_type *device, uint32_t iterations, bool gyro, bool accel, bool magnet)
{
	if (!device)
	{
		device_imu_error("No device");
		return DEVICE_IMU_ERROR_NO_DEVICE;
	}

	if (!device->handle)
	{
		device_imu_error("No handle");
		return DEVICE_IMU_ERROR_NO_HANDLE;
	}

	if (!device->calibration)
	{
		device_imu_error("No calibration allocated");
		return DEVICE_IMU_ERROR_NO_ALLOCATION;
	}

	if (MAX_PACKET_SIZE != sizeof(device_imu_packet_type))
	{
		device_imu_error("Not proper size");
		return DEVICE_IMU_ERROR_WRONG_SIZE;
	}

	device_imu_packet_type packet;
	int transferred;

	bool initialized = false;

	FusionVector cal_gyroscope;
	FusionVector cal_accelerometer;

	FusionMatrix softIronMatrix;
	FusionVector hardIronOffset;

	const float factor = iterations > 0 ? 1.0f / ((float)iterations) : 0.0f;

	FusionVector prev_accel;
	while (iterations > 0)
	{
		memset(&packet, 0, sizeof(device_imu_packet_type));

		transferred = hid_read(
				device->handle,
				(uint8_t *)&packet,
				MAX_PACKET_SIZE);

		if (transferred == -1)
		{
			device_imu_error("Device may be unplugged");
			return DEVICE_IMU_ERROR_UNPLUGGED;
		}

		if (transferred == 0)
		{
			continue;
		}

		if (MAX_PACKET_SIZE != transferred)
		{
			device_imu_error("Unexpected packet size");
			return DEVICE_IMU_ERROR_UNEXPECTED;
		}

		if ((packet.signature[0] != 0x01) || (packet.signature[1] != 0x02))
		{
			continue;
		}

		FusionVector gyroscope;
		FusionVector accelerometer;
		FusionVector magnetometer;

		readIMU_from_packet(&packet, &gyroscope, &accelerometer, &magnetometer);

		pre_biased_coordinate_system(&gyroscope);
		pre_biased_coordinate_system(&accelerometer);
		pre_biased_coordinate_system(&magnetometer);

		if (initialized)
		{
			cal_gyroscope = FusionVectorAdd(cal_gyroscope, gyroscope);
			cal_accelerometer = FusionVectorAdd(cal_accelerometer, FusionVectorSubtract(accelerometer, prev_accel));
		}
		else
		{
			cal_gyroscope = gyroscope;
			cal_accelerometer = FUSION_VECTOR_ZERO;
		}

		prev_accel = accelerometer;

		iterate_iron_offset_estimation(
				&magnetometer,
				&softIronMatrix,
				&hardIronOffset);

		iterations--;
	}

	if (factor > 0.0f)
	{
		if (gyro)
		{
			device->calibration->gyroscopeOffset = FusionVectorAdd(
					device->calibration->gyroscopeOffset,
					FusionVectorMultiplyScalar(
							cal_gyroscope,
							FusionDegreesToRadians(factor)));
		}

		if (accel)
		{
			device->calibration->accelerometerOffset = FusionVectorAdd(
					device->calibration->accelerometerOffset,
					FusionVectorMultiplyScalar(
							cal_accelerometer,
							factor * GRAVITY_G));
		}

		if (magnet)
		{
			device->calibration->softIronMatrix = softIronMatrix;
			device->calibration->hardIronOffset = hardIronOffset;
		}
	}

	return DEVICE_IMU_ERROR_NO_ERROR;
}

#define STILL_WINDOW 1000         // samples, one second
#define STILL_WINDOWS_REQUIRED 5  // consecutive still windows before learning
#define STILL_WINDOWS_FIRST 10    // before the first estimate, which is taken as it is
#define STILL_MAX_DEVIATION 0.10  // deg/s, sensor noise is 0.06 to 0.08, a resting head above 0.3
#define STILL_MAX_CHANGE 0.03f    // deg/s between consecutive windows
#define STILL_MAX_BIAS 0.75f      // deg/s
#define LEARN_WEIGHT 0.05f        // per still window: half of an error is gone after 14 s
#define LEARN_MAX_STEP 0.003f     // deg/s per still window
#define REFERENCE_TEMPERATURE 30.0f  // °C, at which gyro_correction applies

// Bias expected at the given temperature
static float expected_bias(const device_imu_type *device, int axis, float temperature)
{
	return device->gyro_correction[axis]
		+ device->gyro_temperature_slope[axis] * (temperature - REFERENCE_TEMPERATURE);
}

// Learns the remaining gyroscope bias, but only while the glasses lie still on a surface.
// Adapting it while they are worn mistakes slow head movements for bias and causes drift.
// A worn head can still look like a resting sensor for a few seconds, so once there is an
// estimate it only moves slowly: ten seconds of false rest shift it by 0.03 deg/s at most.
static void update_gyro_correction(device_imu_type *device, const FusionVector *gyroscope)
{
	for (int i = 0; i < 3; i++)
	{
		const double value = gyroscope->array[i];
		device->still_sum[i] += value;
		device->still_square_sum[i] += value * value;
	}
	device->still_temperature_sum += device->temperature;
	if (++device->still_samples < STILL_WINDOW)
	{
		return;
	}

	bool still = true;
	float mean[3];
	for (int i = 0; i < 3; i++)
	{
		const double m = device->still_sum[i] / STILL_WINDOW;
		const double variance = device->still_square_sum[i] / STILL_WINDOW - m * m;
		mean[i] = (float)m;
		still = still && variance < STILL_MAX_DEVIATION * STILL_MAX_DEVIATION && fabsf(mean[i]) < STILL_MAX_BIAS;
		still = still && (device->still_windows == 0 || fabsf(mean[i] - device->still_previous[i]) < STILL_MAX_CHANGE);
		device->still_previous[i] = mean[i];
		device->still_sum[i] = 0.0;
		device->still_square_sum[i] = 0.0;
	}
	const float temperature = (float)(device->still_temperature_sum / STILL_WINDOW);
	device->still_temperature_sum = 0.0;
	device->still_samples = 0;
	device->still_windows = still ? device->still_windows + 1 : 0;

	const bool first = device->gyro_correction_updates == 0;
	if (device->still_windows >= (first ? STILL_WINDOWS_FIRST : STILL_WINDOWS_REQUIRED))
	{
		for (int i = 0; i < 3; i++)
		{
			const float error = mean[i] - expected_bias(device, i, temperature);
			device->gyro_correction[i] += first ? error
				: fmaxf(-LEARN_MAX_STEP, fminf(LEARN_MAX_STEP, error * LEARN_WEIGHT));
			device->still_last_mean[i] = mean[i];
		}
		device->still_last_temperature = temperature;
		device->gyro_correction_updates++;
	}
}

device_imu_error_type device_imu_read(device_imu_type *device, int timeout)
{
	if (!device)
	{
		device_imu_error("No device");
		return DEVICE_IMU_ERROR_NO_DEVICE;
	}

	if (!device->handle)
	{
		device_imu_error("No handle");
		return DEVICE_IMU_ERROR_NO_HANDLE;
	}

	if (MAX_PACKET_SIZE != sizeof(device_imu_packet_type))
	{
		device_imu_error("Not proper size");
		return DEVICE_IMU_ERROR_WRONG_SIZE;
	}

	device_imu_packet_type packet;
	memset(&packet, 0, sizeof(device_imu_packet_type));

	int transferred = hid_read_timeout(
			device->handle,
			(uint8_t *)&packet,
			MAX_PACKET_SIZE,
			timeout);

	if (transferred == -1)
	{
		device_imu_error("Device may be unplugged");
		return DEVICE_IMU_ERROR_UNPLUGGED;
	}

	if (transferred == 0)
	{
		return DEVICE_IMU_ERROR_NO_ERROR;
	}

	if (MAX_PACKET_SIZE != transferred)
	{
		device_imu_error("Unexpected packet size");
		return DEVICE_IMU_ERROR_UNEXPECTED;
	}

	const uint64_t timestamp = le64toh(packet.timestamp);

	if ((packet.signature[0] == 0xaa) && (packet.signature[1] == 0x53))
	{
		device_imu_callback(device, timestamp, DEVICE_IMU_EVENT_INIT);
		return DEVICE_IMU_ERROR_NO_ERROR;
	}

	if ((packet.signature[0] != 0x01) || (packet.signature[1] != 0x02))
	{
		device_imu_error("Not matching signature");
		return DEVICE_IMU_ERROR_WRONG_SIGNATURE;
	}

	// The first sample has no predecessor; using the device uptime as the time step
	// would rotate the initial orientation arbitrarily.
	const uint64_t delta = device->last_timestamp ? timestamp - device->last_timestamp : 0;
	const float deltaTime = (float)((double)delta / 1e9);

	device->last_timestamp = timestamp;

	int16_t temperature = pack16bit_signed(packet.temperature);

	// According to the ICM-42688-P datasheet: (offset: 25 °C, sensitivity: 132.48 LSB/°C)
	device->temperature = ((float)temperature) / 132.48f + 25.0f;

	FusionVector gyroscope;
	FusionVector accelerometer;
	FusionVector magnetometer;

	readIMU_from_packet(&packet, &gyroscope, &accelerometer, &magnetometer);
	apply_calibration(device, &gyroscope, &accelerometer, &magnetometer);

	update_gyro_correction(device, &gyroscope);
	for (int i = 0; i < 3; i++)
	{
		gyroscope.array[i] -= expected_bias(device, i, device->temperature);
		device->rotation_rate[i] = gyroscope.array[i];
	}

#ifndef NDEBUG
	printf("G: %.2f %.2f %.2f\n", gyroscope.axis.x, gyroscope.axis.y, gyroscope.axis.z);
	printf("A: %.2f %.2f %.2f\n", accelerometer.axis.x, accelerometer.axis.y, accelerometer.axis.z);
	printf("M: %.2f %.2f %.2f\n", magnetometer.axis.x, magnetometer.axis.y, magnetometer.axis.z);
#endif

	if (device->ahrs)
	{
		if (isnan(magnetometer.axis.x) || isnan(magnetometer.axis.x) || isnan(magnetometer.axis.x))
		{
			FusionAhrsUpdateNoMagnetometer((FusionAhrs *)device->ahrs, gyroscope, accelerometer, deltaTime);
		}
		else
		{
			/* The magnetometer seems to make results of sensor fusion generally worse. So it is not used currently. */
			// FusionAhrsUpdate((FusionAhrs*) device->ahrs, gyroscope, accelerometer, magnetometer, deltaTime);
			FusionAhrsUpdateNoMagnetometer((FusionAhrs *)device->ahrs, gyroscope, accelerometer, deltaTime);
		}

		const device_imu_quat_type orientation = device_imu_get_orientation(device->ahrs);

		// TODO: fix detection of this case; quat.x as a nan value is only a side-effect of some issue with ahrs or
		//       the gyro/accel/magnet readings
		if (isnan(orientation.x) || isnan(orientation.y) || isnan(orientation.z) || isnan(orientation.w))
		{
			device_imu_error("Invalid orientation reading");
			return DEVICE_IMU_ERROR_INVALID_VALUE;
		}
	}

	device_imu_callback(device, timestamp, DEVICE_IMU_EVENT_UPDATE);
	return DEVICE_IMU_ERROR_NO_ERROR;
}

device_imu_vec3_type device_imu_get_earth_acceleration(const device_imu_ahrs_type *ahrs)
{
	FusionVector acceleration = ahrs ? FusionAhrsGetEarthAcceleration((const FusionAhrs *)ahrs) : FUSION_VECTOR_ZERO;
	device_imu_vec3_type a;
	a.x = acceleration.axis.x;
	a.y = acceleration.axis.y;
	a.z = acceleration.axis.z;
	return a;
}

device_imu_vec3_type device_imu_get_linear_acceleration(const device_imu_ahrs_type *ahrs)
{
	FusionVector acceleration = ahrs ? FusionAhrsGetLinearAcceleration((const FusionAhrs *)ahrs) : FUSION_VECTOR_ZERO;
	device_imu_vec3_type a;
	a.x = acceleration.axis.x;
	a.y = acceleration.axis.y;
	a.z = acceleration.axis.z;
	return a;
}

device_imu_quat_type device_imu_get_orientation(const device_imu_ahrs_type *ahrs)
{
	FusionQuaternion quaternion = ahrs ? FusionAhrsGetQuaternion((const FusionAhrs *)ahrs) : FUSION_IDENTITY_QUATERNION;
	device_imu_quat_type q;
	q.x = quaternion.element.x;
	q.y = quaternion.element.y;
	q.z = quaternion.element.z;
	q.w = quaternion.element.w;
	return q;
}

device_imu_euler_type device_imu_get_euler(device_imu_quat_type quat)
{
	FusionQuaternion quaternion;
	quaternion.element.x = quat.x;
	quaternion.element.y = quat.y;
	quaternion.element.z = quat.z;
	quaternion.element.w = quat.w;
	FusionEuler euler = FusionQuaternionToEuler(quaternion);
	device_imu_euler_type e;
	e.roll = euler.angle.roll;
	e.pitch = euler.angle.pitch;
	e.yaw = euler.angle.yaw;
	return e;
}

device_imu_error_type device_imu_close(device_imu_type *device)
{
	if (!device)
	{
		device_imu_error("No device");
		return DEVICE_IMU_ERROR_NO_DEVICE;
	}

	if (device->calibration)
	{
		free(device->calibration);
	}

	if (device->ahrs)
	{
		free(device->ahrs);
	}

	if (device->offset)
	{
		free(device->offset);
	}

	if (device->serial_number)
	{
		free(device->serial_number);
	}

	if (device->calibration_json)
	{
		free(device->calibration_json);
	}

	if (device->handle)
	{
		hid_close(device->handle);
	}

	memset(device, 0, sizeof(device_imu_type));
	device_exit();

	return DEVICE_IMU_ERROR_NO_ERROR;
}
