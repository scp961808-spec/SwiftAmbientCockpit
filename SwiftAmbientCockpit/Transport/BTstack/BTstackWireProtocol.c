#include "BTstackWireProtocol.h"

#include <string.h>

static void btstack_write_le16(uint8_t *dst, uint16_t value) {
    dst[0] = (uint8_t)(value & 0xFFu);
    dst[1] = (uint8_t)((value >> 8) & 0xFFu);
}

static uint16_t btstack_read_le16(const uint8_t *src, size_t offset) {
    return (uint16_t)((uint16_t)src[offset] | ((uint16_t)src[offset + 1] << 8));
}

static void btstack_write_header(uint8_t *buf,
                                 uint16_t pkt_type,
                                 uint16_t channel,
                                 uint16_t size) {
    btstack_write_le16(buf, pkt_type);
    btstack_write_le16(buf + 2, channel);
    btstack_write_le16(buf + 4, size);
}

static int btstack_hex_nibble(char c) {
    if (c >= '0' && c <= '9') {
        return (int)(c - '0');
    }
    if (c >= 'A' && c <= 'F') {
        return (int)(c - 'A') + 10;
    }
    if (c >= 'a' && c <= 'f') {
        return (int)(c - 'a') + 10;
    }
    return -1;
}

int btstack_parse_bd_addr(const char *mac_str, uint8_t out_addr[6]) {
    uint8_t parsed[6];
    size_t i;

    if (mac_str == NULL || out_addr == NULL) {
        return 0;
    }

    for (i = 0; i < 6; ++i) {
        size_t base = i * 3;
        int hi = btstack_hex_nibble(mac_str[base]);
        int lo = btstack_hex_nibble(mac_str[base + 1]);
        if (hi < 0 || lo < 0) {
            return 0;
        }
        if (i < 5) {
            if (mac_str[base + 2] != ':') {
                return 0;
            }
        } else {
            if (mac_str[base + 2] != '\0') {
                return 0;
            }
        }
        parsed[i] = (uint8_t)((hi << 4) | lo);
    }

    memcpy(out_addr, parsed, sizeof(parsed));
    return 1;
}

size_t btstack_build_power_mode_packet(uint8_t on, uint8_t *buf, size_t cap) {
    const size_t total = BTSTACK_HEADER_SIZE + 4u;
    if (buf == NULL || cap < total) {
        return 0;
    }

    btstack_write_header(buf, BTSTACK_PKT_HCI_COMMAND, 0x0000u, 0x0004u);
    btstack_write_le16(buf + 6, BTSTACK_OPCODE_SET_POWER_MODE);
    buf[8] = 0x01u;
    buf[9] = on;
    return total;
}

size_t btstack_build_rfcomm_create_packet(const uint8_t addr_be[6],
                                          uint8_t channel,
                                          uint8_t *buf,
                                          size_t cap) {
    const size_t total = BTSTACK_HEADER_SIZE + 10u;
    size_t i;

    if (addr_be == NULL || buf == NULL || cap < total) {
        return 0;
    }

    btstack_write_header(buf, BTSTACK_PKT_HCI_COMMAND, 0x0000u, 0x000Au);
    btstack_write_le16(buf + 6, BTSTACK_OPCODE_RFCOMM_CREATE_CHANNEL);
    buf[8] = 0x07u;
    for (i = 0; i < 6; ++i) {
        buf[9 + i] = addr_be[5 - i];
    }
    buf[15] = channel;
    return total;
}

size_t btstack_build_rfcomm_disconnect_packet(uint16_t rfcomm_cid,
                                              uint8_t reason,
                                              uint8_t *buf,
                                              size_t cap) {
    const size_t total = BTSTACK_HEADER_SIZE + 6u;
    if (buf == NULL || cap < total) {
        return 0;
    }

    btstack_write_header(buf, BTSTACK_PKT_HCI_COMMAND, 0x0000u, 0x0006u);
    btstack_write_le16(buf + 6, BTSTACK_OPCODE_RFCOMM_DISCONNECT);
    buf[8] = 0x03u;
    btstack_write_le16(buf + 9, rfcomm_cid);
    buf[11] = reason;
    return total;
}

size_t btstack_build_pin_reply_packet(const uint8_t addr_le[6],
                                      const char *pin,
                                      uint8_t *buf,
                                      size_t cap) {
    const size_t total = BTSTACK_HEADER_SIZE + 26u;
    size_t pin_len = 0;

    if (addr_le == NULL || pin == NULL || buf == NULL || cap < total) {
        return 0;
    }

    while (pin_len < 16u && pin[pin_len] != '\0') {
        ++pin_len;
    }

    btstack_write_header(buf, BTSTACK_PKT_HCI_COMMAND, 0x0000u, 0x001Au);
    btstack_write_le16(buf + 6, BTSTACK_OPCODE_HCI_PIN_REPLY);
    buf[8] = 0x17u;
    memcpy(buf + 9, addr_le, 6u);
    buf[15] = (uint8_t)pin_len;
    memset(buf + 16, 0, 16u);
    if (pin_len > 0u) {
        memcpy(buf + 16, pin, pin_len);
    }
    return total;
}

size_t btstack_build_user_confirm_packet(const uint8_t addr_le[6],
                                         uint8_t *buf,
                                         size_t cap) {
    const size_t total = BTSTACK_HEADER_SIZE + 9u;
    if (addr_le == NULL || buf == NULL || cap < total) {
        return 0;
    }

    btstack_write_header(buf, BTSTACK_PKT_HCI_COMMAND, 0x0000u, 0x0009u);
    btstack_write_le16(buf + 6, BTSTACK_OPCODE_HCI_USER_CONFIRM_REPLY);
    buf[8] = 0x06u;
    memcpy(buf + 9, addr_le, 6u);
    return total;
}

size_t btstack_build_rfcomm_data_packet(uint16_t rfcomm_cid,
                                        const uint8_t *payload,
                                        uint16_t len,
                                        uint8_t *buf,
                                        size_t cap) {
    const size_t total = (size_t)BTSTACK_HEADER_SIZE + (size_t)len;
    if (buf == NULL || cap < total) {
        return 0;
    }
    if (len > 0u && payload == NULL) {
        return 0;
    }

    btstack_write_header(buf, BTSTACK_PKT_RFCOMM_DATA, rfcomm_cid, len);
    if (len > 0u) {
        memcpy(buf + BTSTACK_HEADER_SIZE, payload, len);
    }
    return total;
}

int btstack_parse_header(const uint8_t hdr[6],
                         uint16_t *out_type,
                         uint16_t *out_channel,
                         uint16_t *out_size) {
    if (hdr == NULL || out_type == NULL || out_channel == NULL || out_size == NULL) {
        return 0;
    }

    *out_type = btstack_read_le16(hdr, 0);
    *out_channel = btstack_read_le16(hdr, 2);
    *out_size = btstack_read_le16(hdr, 4);
    return 1;
}

int btstack_parse_rfcomm_opened(const uint8_t *event,
                                size_t size,
                                uint8_t *out_status,
                                uint16_t *out_cid,
                                uint16_t *out_mtu) {
    if (event == NULL || out_status == NULL || out_cid == NULL || out_mtu == NULL) {
        return 0;
    }
    if (size < 16u || event[0] != BTSTACK_EVT_RFCOMM_OPENED) {
        return 0;
    }

    *out_status = event[2];
    *out_cid = btstack_read_le16(event, 12);
    *out_mtu = btstack_read_le16(event, 14);
    return 1;
}
