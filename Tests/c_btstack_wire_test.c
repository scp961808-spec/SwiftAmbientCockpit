/*
 * c_btstack_wire_test.c
 *
 * Pure C99 unit test suite exercising every constant, builder, parser, and
 * defensive boundary guard in BTstackWireProtocol.h/.c.
 */

#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "../SwiftAmbientCockpit/Transport/BTstack/BTstackWireProtocol.h"

static void test_constants(void) {
    assert(strcmp(BTSTACK_UNIX_PATH_ROOTFUL, "/tmp/BTstack") == 0);
    assert(strcmp(BTSTACK_UNIX_PATH_ROOTLESS, "/var/jb/tmp/BTstack") == 0);
    assert(BTSTACK_DEFAULT_TCP_PORT == 13333);
    assert(BTSTACK_HEADER_SIZE == 6);

    assert(BTSTACK_PKT_HCI_COMMAND == 0x01u);
    assert(BTSTACK_PKT_HCI_EVENT == 0x04u);
    assert(BTSTACK_PKT_RFCOMM_DATA == 0x07u);

    assert(BTSTACK_OPCODE_GET_STATE == 0xF401u);
    assert(BTSTACK_OPCODE_SET_POWER_MODE == 0xF402u);
    assert(BTSTACK_OPCODE_RFCOMM_CREATE_CHANNEL == 0xF440u);
    assert(BTSTACK_OPCODE_RFCOMM_DISCONNECT == 0xF441u);
    assert(BTSTACK_OPCODE_HCI_PIN_REPLY == 0x040Du);
    assert(BTSTACK_OPCODE_HCI_USER_CONFIRM_REPLY == 0x042Cu);

    assert(BTSTACK_EVT_STATE == 0x60u);
    assert(BTSTACK_EVT_POWERON_FAILED == 0x62u);
    assert(BTSTACK_EVT_DISCONNECTION_COMPLETE == 0x05u);
    assert(BTSTACK_EVT_PIN_CODE_REQUEST == 0x16u);
    assert(BTSTACK_EVT_USER_CONFIRM_REQUEST == 0x33u);
    assert(BTSTACK_EVT_RFCOMM_OPENED == 0x80u);
    assert(BTSTACK_EVT_RFCOMM_CLOSED == 0x81u);

    assert(BTSTACK_HCI_STATE_WORKING == 0x02u);
}

static void test_parse_bd_addr(void) {
    uint8_t addr[6];
    const uint8_t expected_upper[6] = {0xAAu, 0xBBu, 0xCCu, 0x11u, 0x22u, 0x33u};
    const uint8_t expected_mixed[6] = {0x00u, 0x1Du, 0xA5u, 0x68u, 0x98u, 0x8Bu};
    const uint8_t sentinel[6] = {0xDEu, 0xADu, 0xBEu, 0xEFu, 0xCAu, 0xFEu};

    assert(btstack_parse_bd_addr("AA:BB:CC:11:22:33", addr) == 1);
    assert(memcmp(addr, expected_upper, sizeof(addr)) == 0);

    assert(btstack_parse_bd_addr("00:1d:A5:68:98:8b", addr) == 1);
    assert(memcmp(addr, expected_mixed, sizeof(addr)) == 0);

    /* Invalid inputs must fail and leave output untouched. */
    memcpy(addr, sentinel, sizeof(addr));
    assert(btstack_parse_bd_addr(NULL, addr) == 0);
    assert(btstack_parse_bd_addr("AA:BB:CC:11:22:33", NULL) == 0);
    assert(btstack_parse_bd_addr("", addr) == 0);
    assert(btstack_parse_bd_addr("AA:BB:CC:11:22", addr) == 0);
    assert(btstack_parse_bd_addr("AA:BB:CC:11:22:33:", addr) == 0);
    assert(btstack_parse_bd_addr("AA:BB:CC:11:22:33\n", addr) == 0);
    assert(btstack_parse_bd_addr("AA-BB-CC-11-22-33", addr) == 0);
    assert(btstack_parse_bd_addr("GG:BB:CC:11:22:33", addr) == 0);
    assert(btstack_parse_bd_addr("AA:BB:CC:11:22:3Z", addr) == 0);
    assert(btstack_parse_bd_addr("A:BB:CC:11:22:33", addr) == 0);
    assert(memcmp(addr, sentinel, sizeof(addr)) == 0);
}

static void test_power_mode_packet(void) {
    uint8_t buf[16];
    const uint8_t expected_on[10] = {
        0x01u, 0x00u, 0x00u, 0x00u, 0x04u, 0x00u,
        0x02u, 0xF4u, 0x01u, 0x01u
    };
    const uint8_t expected_off[10] = {
        0x01u, 0x00u, 0x00u, 0x00u, 0x04u, 0x00u,
        0x02u, 0xF4u, 0x01u, 0x00u
    };

    assert(btstack_build_power_mode_packet(1u, buf, sizeof(buf)) == 10u);
    assert(memcmp(buf, expected_on, 10u) == 0);

    assert(btstack_build_power_mode_packet(0u, buf, 10u) == 10u);
    assert(memcmp(buf, expected_off, 10u) == 0);

    /* Short buffers and NULL guards. */
    assert(btstack_build_power_mode_packet(1u, NULL, 10u) == 0u);
    assert(btstack_build_power_mode_packet(1u, buf, 0u) == 0u);
    assert(btstack_build_power_mode_packet(1u, buf, 9u) == 0u);
}

static void test_rfcomm_create_packet(void) {
    uint8_t addr_be[6];
    uint8_t buf[20];
    /* AA:BB:CC:11:22:33 (big-endian) -> 33 22 11 CC BB AA (little-endian on wire). */
    const uint8_t expected[16] = {
        0x01u, 0x00u, 0x00u, 0x00u, 0x0Au, 0x00u,
        0x40u, 0xF4u, 0x07u,
        0x33u, 0x22u, 0x11u, 0xCCu, 0xBBu, 0xAAu,
        0x01u
    };

    assert(btstack_parse_bd_addr("AA:BB:CC:11:22:33", addr_be) == 1);
    assert(btstack_build_rfcomm_create_packet(addr_be, 1u, buf, sizeof(buf)) == 16u);
    assert(memcmp(buf, expected, 16u) == 0);

    /* Channel boundary test (channel 30) and exact capacity. */
    assert(btstack_build_rfcomm_create_packet(addr_be, 30u, buf, 16u) == 16u);
    assert(buf[15] == 30u);

    /* Short buffers and NULL guards. */
    assert(btstack_build_rfcomm_create_packet(NULL, 1u, buf, sizeof(buf)) == 0u);
    assert(btstack_build_rfcomm_create_packet(addr_be, 1u, NULL, sizeof(buf)) == 0u);
    assert(btstack_build_rfcomm_create_packet(addr_be, 1u, buf, 0u) == 0u);
    assert(btstack_build_rfcomm_create_packet(addr_be, 1u, buf, 15u) == 0u);
}

static void test_rfcomm_disconnect_packet(void) {
    uint8_t buf[16];
    const uint8_t expected[12] = {
        0x01u, 0x00u, 0x00u, 0x00u, 0x06u, 0x00u,
        0x41u, 0xF4u, 0x03u,
        0x34u, 0x12u,
        0x13u
    };

    assert(btstack_build_rfcomm_disconnect_packet(0x1234u, 0x13u, buf, sizeof(buf)) == 12u);
    assert(memcmp(buf, expected, 12u) == 0);
    assert(btstack_build_rfcomm_disconnect_packet(0x0001u, 0x00u, buf, 12u) == 12u);

    assert(btstack_build_rfcomm_disconnect_packet(0x1234u, 0x13u, NULL, 12u) == 0u);
    assert(btstack_build_rfcomm_disconnect_packet(0x1234u, 0x13u, buf, 0u) == 0u);
    assert(btstack_build_rfcomm_disconnect_packet(0x1234u, 0x13u, buf, 11u) == 0u);
}

static void test_pin_reply_packet(void) {
    const uint8_t addr_le[6] = {0x33u, 0x22u, 0x11u, 0xCCu, 0xBBu, 0xAAu};
    uint8_t buf[40];
    uint8_t expected[32];
    size_t i;

    memset(buf, 0xA5, sizeof(buf));
    memset(expected, 0, sizeof(expected));
    expected[0] = 0x01u; expected[1] = 0x00u;
    expected[2] = 0x00u; expected[3] = 0x00u;
    expected[4] = 0x1Au; expected[5] = 0x00u;
    expected[6] = 0x0Du; expected[7] = 0x04u;
    expected[8] = 0x17u;
    memcpy(expected + 9, addr_le, 6u);
    expected[15] = 4u;
    expected[16] = '1';
    expected[17] = '2';
    expected[18] = '3';
    expected[19] = '4';

    assert(btstack_build_pin_reply_packet(addr_le, "1234", buf, sizeof(buf)) == 32u);
    assert(memcmp(buf, expected, 32u) == 0);
    /* Ensure zero padding didn't spill past byte 31. */
    assert(buf[32] == 0xA5u);

    /* Empty PIN is valid with length 0 and 16 zero bytes. */
    memset(buf, 0xFF, sizeof(buf));
    assert(btstack_build_pin_reply_packet(addr_le, "", buf, 32u) == 32u);
    assert(buf[15] == 0u);
    for (i = 16u; i < 32u; ++i) {
        assert(buf[i] == 0u);
    }

    /* PIN longer than 16 bytes must be safely truncated to 16. */
    memset(buf, 0xA5, sizeof(buf));
    assert(btstack_build_pin_reply_packet(addr_le, "0123456789ABCDEFGH", buf, sizeof(buf)) == 32u);
    assert(buf[15] == 16u);
    assert(memcmp(buf + 16, "0123456789ABCDEF", 16u) == 0);
    assert(buf[32] == 0xA5u);

    /* Short buffers and NULL guards. */
    assert(btstack_build_pin_reply_packet(NULL, "1234", buf, sizeof(buf)) == 0u);
    assert(btstack_build_pin_reply_packet(addr_le, NULL, buf, sizeof(buf)) == 0u);
    assert(btstack_build_pin_reply_packet(addr_le, "1234", NULL, sizeof(buf)) == 0u);
    assert(btstack_build_pin_reply_packet(addr_le, "1234", buf, 0u) == 0u);
    assert(btstack_build_pin_reply_packet(addr_le, "1234", buf, 31u) == 0u);
}

static void test_user_confirm_packet(void) {
    const uint8_t addr_le[6] = {0x33u, 0x22u, 0x11u, 0xCCu, 0xBBu, 0xAAu};
    uint8_t buf[20];
    const uint8_t expected[15] = {
        0x01u, 0x00u, 0x00u, 0x00u, 0x09u, 0x00u,
        0x2Cu, 0x04u, 0x06u,
        0x33u, 0x22u, 0x11u, 0xCCu, 0xBBu, 0xAAu
    };

    assert(btstack_build_user_confirm_packet(addr_le, buf, sizeof(buf)) == 15u);
    assert(memcmp(buf, expected, 15u) == 0);
    assert(btstack_build_user_confirm_packet(addr_le, buf, 15u) == 15u);

    assert(btstack_build_user_confirm_packet(NULL, buf, sizeof(buf)) == 0u);
    assert(btstack_build_user_confirm_packet(addr_le, NULL, sizeof(buf)) == 0u);
    assert(btstack_build_user_confirm_packet(addr_le, buf, 0u) == 0u);
    assert(btstack_build_user_confirm_packet(addr_le, buf, 14u) == 0u);
}

static void test_rfcomm_data_packet(void) {
    const uint8_t payload[4] = {'A', 'T', 'Z', '\r'};
    uint8_t buf[16];
    const uint8_t expected[10] = {
        0x07u, 0x00u, 0x42u, 0x00u, 0x04u, 0x00u,
        'A', 'T', 'Z', '\r'
    };

    assert(btstack_build_rfcomm_data_packet(0x0042u, payload, 4u, buf, sizeof(buf)) == 10u);
    assert(memcmp(buf, expected, 10u) == 0);
    assert(btstack_build_rfcomm_data_packet(0x0042u, payload, 4u, buf, 10u) == 10u);

    /* Zero-length RFCOMM frame with NULL payload is valid. */
    assert(btstack_build_rfcomm_data_packet(0x0102u, NULL, 0u, buf, 6u) == 6u);
    assert(buf[0] == 0x07u && buf[1] == 0x00u);
    assert(buf[2] == 0x02u && buf[3] == 0x01u);
    assert(buf[4] == 0x00u && buf[5] == 0x00u);

    /* Error guards. */
    assert(btstack_build_rfcomm_data_packet(0x0042u, payload, 4u, NULL, sizeof(buf)) == 0u);
    assert(btstack_build_rfcomm_data_packet(0x0042u, NULL, 4u, buf, sizeof(buf)) == 0u);
    assert(btstack_build_rfcomm_data_packet(0x0042u, payload, 4u, buf, 9u) == 0u);
    assert(btstack_build_rfcomm_data_packet(0x0042u, NULL, 0u, buf, 5u) == 0u);
}

static void test_parse_header(void) {
    uint8_t pkt[16];
    uint16_t type = 0u;
    uint16_t ch = 0u;
    uint16_t sz = 0u;
    const uint8_t synthetic[6] = {0x04u, 0x00u, 0x34u, 0x12u, 0xCDu, 0xABu};

    assert(btstack_build_rfcomm_data_packet(0x0205u, (const uint8_t *)"010B\r", 5u, pkt, sizeof(pkt)) == 11u);
    assert(btstack_parse_header(pkt, &type, &ch, &sz) == 1);
    assert(type == BTSTACK_PKT_RFCOMM_DATA);
    assert(ch == 0x0205u);
    assert(sz == 5u);

    assert(btstack_parse_header(synthetic, &type, &ch, &sz) == 1);
    assert(type == BTSTACK_PKT_HCI_EVENT);
    assert(ch == 0x1234u);
    assert(sz == 0xABCDu);

    assert(btstack_parse_header(NULL, &type, &ch, &sz) == 0);
    assert(btstack_parse_header(synthetic, NULL, &ch, &sz) == 0);
    assert(btstack_parse_header(synthetic, &type, NULL, &sz) == 0);
    assert(btstack_parse_header(synthetic, &type, &ch, NULL) == 0);
}

static void test_parse_rfcomm_opened(void) {
    uint8_t evt_ok[16] = {
        0x80u, 0x0Eu, 0x00u,
        0x33u, 0x22u, 0x11u, 0xCCu, 0xBBu, 0xAAu,
        0x00u, 0x00u, 0x01u,
        0x45u, 0x01u, /* cid = 0x0145 */
        0xE0u, 0x03u  /* mtu = 0x03E0 (992) */
    };
    uint8_t evt_err[18] = {
        0x80u, 0x10u, 0x04u,
        0x33u, 0x22u, 0x11u, 0xCCu, 0xBBu, 0xAAu,
        0x00u, 0x00u, 0x01u,
        0x00u, 0x00u,
        0x00u, 0x00u,
        0x00u, 0x00u
    };
    uint8_t evt_wrong[16];
    uint8_t status = 0xFFu;
    uint16_t cid = 0xFFFFu;
    uint16_t mtu = 0xFFFFu;

    assert(btstack_parse_rfcomm_opened(evt_ok, sizeof(evt_ok), &status, &cid, &mtu) == 1);
    assert(status == 0x00u);
    assert(cid == 0x0145u);
    assert(mtu == 992u);

    assert(btstack_parse_rfcomm_opened(evt_err, sizeof(evt_err), &status, &cid, &mtu) == 1);
    assert(status == 0x04u);
    assert(cid == 0u);
    assert(mtu == 0u);

    /* Reject wrong event type, short buffers, and NULL pointers. */
    memcpy(evt_wrong, evt_ok, sizeof(evt_ok));
    evt_wrong[0] = BTSTACK_EVT_RFCOMM_CLOSED;
    assert(btstack_parse_rfcomm_opened(evt_wrong, sizeof(evt_wrong), &status, &cid, &mtu) == 0);
    assert(btstack_parse_rfcomm_opened(evt_ok, 0u, &status, &cid, &mtu) == 0);
    assert(btstack_parse_rfcomm_opened(evt_ok, 15u, &status, &cid, &mtu) == 0);
    assert(btstack_parse_rfcomm_opened(NULL, sizeof(evt_ok), &status, &cid, &mtu) == 0);
    assert(btstack_parse_rfcomm_opened(evt_ok, sizeof(evt_ok), NULL, &cid, &mtu) == 0);
    assert(btstack_parse_rfcomm_opened(evt_ok, sizeof(evt_ok), &status, NULL, &mtu) == 0);
    assert(btstack_parse_rfcomm_opened(evt_ok, sizeof(evt_ok), &status, &cid, NULL) == 0);
}

int main(void) {
    test_constants();
    test_parse_bd_addr();
    test_power_mode_packet();
    test_rfcomm_create_packet();
    test_rfcomm_disconnect_packet();
    test_pin_reply_packet();
    test_user_confirm_packet();
    test_rfcomm_data_packet();
    test_parse_header();
    test_parse_rfcomm_opened();

    puts("PASS: c_btstack_wire_test (10/10 test groups passed under C99)");
    return 0;
}
