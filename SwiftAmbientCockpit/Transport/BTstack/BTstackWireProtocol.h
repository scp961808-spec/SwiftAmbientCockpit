#ifndef BTSTACK_WIRE_PROTOCOL_H
#define BTSTACK_WIRE_PROTOCOL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define BTSTACK_UNIX_PATH_ROOTFUL  "/tmp/BTstack"
#define BTSTACK_UNIX_PATH_ROOTLESS "/var/jb/tmp/BTstack"
#define BTSTACK_DEFAULT_TCP_PORT   13333
#define BTSTACK_HEADER_SIZE        6

#define BTSTACK_PKT_HCI_COMMAND    0x01u
#define BTSTACK_PKT_HCI_EVENT      0x04u
#define BTSTACK_PKT_RFCOMM_DATA    0x07u

#define BTSTACK_OPCODE_GET_STATE             0xF401u
#define BTSTACK_OPCODE_SET_POWER_MODE        0xF402u
#define BTSTACK_OPCODE_RFCOMM_CREATE_CHANNEL 0xF440u
#define BTSTACK_OPCODE_RFCOMM_DISCONNECT     0xF441u
#define BTSTACK_OPCODE_HCI_PIN_REPLY         0x040Du
#define BTSTACK_OPCODE_HCI_USER_CONFIRM_REPLY 0x042Cu

#define BTSTACK_EVT_STATE                    0x60u
#define BTSTACK_EVT_POWERON_FAILED           0x62u
#define BTSTACK_EVT_DISCONNECTION_COMPLETE   0x05u
#define BTSTACK_EVT_PIN_CODE_REQUEST         0x16u
#define BTSTACK_EVT_USER_CONFIRM_REQUEST     0x33u
#define BTSTACK_EVT_RFCOMM_OPENED            0x80u
#define BTSTACK_EVT_RFCOMM_CLOSED            0x81u

#define BTSTACK_HCI_STATE_WORKING            0x02u

/**
 * Parses a canonical MAC string ("AA:BB:CC:11:22:33") into big-endian bytes.
 * Returns 1 on valid input, 0 otherwise.
 */
int btstack_parse_bd_addr(const char *mac_str, uint8_t out_addr[6]);

/**
 * Builds a 10-byte BTstack SET_POWER_MODE command packet:
 * 6B header [0x01, 0x00, 0x04] + [0xF402 LE, 0x01, on].
 * Returns bytes written (10), or 0 on invalid arguments/capacity.
 */
size_t btstack_build_power_mode_packet(uint8_t on, uint8_t *buf, size_t cap);

/**
 * Builds a 16-byte BTstack RFCOMM_CREATE_CHANNEL command packet:
 * 6B header [0x01, 0x00, 0x0A] + [0xF440 LE, 0x07, addr_be[5..0], channel].
 * Returns bytes written (16), or 0 on invalid arguments/capacity.
 */
size_t btstack_build_rfcomm_create_packet(const uint8_t addr_be[6],
                                          uint8_t channel,
                                          uint8_t *buf,
                                          size_t cap);

/**
 * Builds a 12-byte BTstack RFCOMM_DISCONNECT command packet:
 * 6B header [0x01, 0x00, 0x06] + [0xF441 LE, 0x03, cid LE, reason].
 * Returns bytes written (12), or 0 on invalid arguments/capacity.
 */
size_t btstack_build_rfcomm_disconnect_packet(uint16_t rfcomm_cid,
                                              uint8_t reason,
                                              uint8_t *buf,
                                              size_t cap);

/**
 * Builds a 32-byte HCI PIN Code Request Reply command packet:
 * 6B header [0x01, 0x00, 0x1A] + [0x040D LE, 0x17, addr_le[6], pin_len, pin_16_zero_padded].
 * Returns bytes written (32), or 0 on invalid arguments/capacity.
 */
size_t btstack_build_pin_reply_packet(const uint8_t addr_le[6],
                                      const char *pin,
                                      uint8_t *buf,
                                      size_t cap);

/**
 * Builds a 15-byte HCI User Confirmation Request Reply command packet:
 * 6B header [0x01, 0x00, 0x09] + [0x042C LE, 0x06, addr_le[6]].
 * Returns bytes written (15), or 0 on invalid arguments/capacity.
 */
size_t btstack_build_user_confirm_packet(const uint8_t addr_le[6],
                                         uint8_t *buf,
                                         size_t cap);

/**
 * Builds a BTstack RFCOMM data packet:
 * 6B header [0x07, rfcomm_cid LE, len LE] + payload[0..len-1].
 * Returns bytes written (6 + len), or 0 on invalid arguments/capacity.
 */
size_t btstack_build_rfcomm_data_packet(uint16_t rfcomm_cid,
                                        const uint8_t *payload,
                                        uint16_t len,
                                        uint8_t *buf,
                                        size_t cap);

/**
 * Parses a 6-byte little-endian BTstack daemon header (type, channel, size).
 * Returns 1 on success, 0 on NULL pointers.
 */
int btstack_parse_header(const uint8_t hdr[6],
                         uint16_t *out_type,
                         uint16_t *out_channel,
                         uint16_t *out_size);

/**
 * Parses an RFCOMM_EVENT_CHANNEL_OPENED (0x80) event payload.
 * Requires size >= 16 and event[0] == 0x80.
 * Extracts status = event[2], cid = le16(event, 12), mtu = le16(event, 14).
 * Returns 1 on success, 0 otherwise.
 */
int btstack_parse_rfcomm_opened(const uint8_t *event,
                                size_t size,
                                uint8_t *out_status,
                                uint16_t *out_cid,
                                uint16_t *out_mtu);

#ifdef __cplusplus
}
#endif

#endif /* BTSTACK_WIRE_PROTOCOL_H */
