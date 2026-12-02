/*
 * qmi_dsd_enable.c - Notify Modem QMI DSD (Service 42 / 0x2A) that HLOS mobile
 * data service switch is enabled (QMI_DSD_NOTIFY_DATA_SETTING_REQ_V01 = 0x0034).
 *
 * On Sony SM8350 Stock Android, proprietary qti-telephony-common sends this
 * notification via QtiOemHook; AOSP/LineageOS GSI does not, leaving Modem DSD
 * data_service_switch=0 and causing SETUP_DATA_CALL to fail with
 * DATA_SETTINGS_DISABLED (0x80f). Setting the runtime Modem DSD switch allows
 * Android's DataNetworkController to manage mobile data & roaming toggles
 * cleanly with zero NV/EFS writes.
 */
#include <linux/qrtr.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#define QMI_SVC_DSD                     42      /* 0x2A */
#define QMI_DSD_NOTIFY_DATA_SETTING_REQ 0x0034
#define QMI_DSD_GET_DATA_SETTING_REQ    0x0035

static int send_qmi(int fd, const struct sockaddr_qrtr *dst, uint16_t txn,
                    uint16_t msg_id, const uint8_t *tlv, uint16_t tlv_len,
                    uint8_t *resp, size_t resp_max)
{
    uint8_t buf[64];
    if ((size_t)(7 + tlv_len) > sizeof(buf))
        return -1;
    buf[0] = 0x00; /* QMI_REQUEST */
    buf[1] = txn & 0xff;
    buf[2] = (txn >> 8) & 0xff;
    buf[3] = msg_id & 0xff;
    buf[4] = (msg_id >> 8) & 0xff;
    buf[5] = tlv_len & 0xff;
    buf[6] = (tlv_len >> 8) & 0xff;
    if (tlv_len)
        memcpy(buf + 7, tlv, tlv_len);

    if (sendto(fd, buf, 7 + tlv_len, 0, (const struct sockaddr *)dst, sizeof(*dst)) < 0)
        return -1;

    struct sockaddr_qrtr src;
    socklen_t slen = sizeof(src);
    ssize_t n = recvfrom(fd, resp, resp_max, 0, (struct sockaddr *)&src, &slen);
    if (n < 14 || resp[0] != 0x02 ||
        resp[3] != (msg_id & 0xff) || resp[4] != ((msg_id >> 8) & 0xff))
        return -1;
    /* Result TLV 0x02: type(1) len(2)=4 result(2) error(2) */
    if (resp[7] != 0x02 || resp[10] != 0x00 || resp[11] != 0x00)
        return -1;
    return (int)n;
}

static int parse_data_switch(const uint8_t *resp, int rlen)
{
    int pos = 7;
    while (pos + 3 <= rlen) {
        uint8_t type = resp[pos];
        uint16_t len = (uint16_t)resp[pos + 1] | ((uint16_t)resp[pos + 2] << 8);
        if (pos + 3 + len > rlen)
            break;
        if (type == 0x10 && len >= 1)
            return resp[pos + 3];
        pos += 3 + len;
    }
    return -1;
}

int main(void)
{
    int fd = socket(AF_QIPCRTR, SOCK_DGRAM, 0);
    if (fd < 0)
        return 1;

    struct timeval tv = { 2, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    struct sockaddr_qrtr me;
    socklen_t mlen = sizeof(me);
    memset(&me, 0, sizeof(me));
    if (getsockname(fd, (struct sockaddr *)&me, &mlen) < 0) {
        close(fd);
        return 1;
    }

    struct qrtr_ctrl_pkt ctrl;
    memset(&ctrl, 0, sizeof(ctrl));
    ctrl.cmd = QRTR_TYPE_NEW_LOOKUP;
    ctrl.server.service = QMI_SVC_DSD;
    ctrl.server.instance = 0;

    struct sockaddr_qrtr ns = { AF_QIPCRTR, me.sq_node, QRTR_PORT_CTRL };
    if (sendto(fd, &ctrl, sizeof(ctrl), 0, (struct sockaddr *)&ns, sizeof(ns)) < 0) {
        close(fd);
        return 1;
    }

    struct sockaddr_qrtr dsd;
    memset(&dsd, 0, sizeof(dsd));
    int found = 0;
    for (;;) {
        struct qrtr_ctrl_pkt pkt;
        ssize_t n = recv(fd, &pkt, sizeof(pkt), 0);
        if (n < (ssize_t)sizeof(pkt))
            break;
        if (pkt.cmd == QRTR_TYPE_NEW_SERVER) {
            if (pkt.server.service == 0 && pkt.server.node == 0 && pkt.server.port == 0)
                break;
            dsd.sq_family = AF_QIPCRTR;
            dsd.sq_node = pkt.server.node;
            dsd.sq_port = pkt.server.port;
            found = 1;
        }
    }

    if (!found) {
        close(fd);
        return 1;
    }

    uint8_t resp[128];
    int rlen = send_qmi(fd, &dsd, 1, QMI_DSD_GET_DATA_SETTING_REQ, NULL, 0, resp, sizeof(resp));
    if (rlen > 0 && parse_data_switch(resp, rlen) == 1) {
        close(fd);
        return 0;
    }

    const uint8_t tlv[] = {
        0x10, 0x01, 0x00, 0x01, /* TLV 0x10: data_service_switch = 1 */
        0x11, 0x01, 0x00, 0x01  /* TLV 0x11: data_service_roaming_switch = 1 */
    };
    if (send_qmi(fd, &dsd, 2, QMI_DSD_NOTIFY_DATA_SETTING_REQ, tlv, sizeof(tlv), resp, sizeof(resp)) < 0) {
        close(fd);
        return 1;
    }

    rlen = send_qmi(fd, &dsd, 3, QMI_DSD_GET_DATA_SETTING_REQ, NULL, 0, resp, sizeof(resp));
    close(fd);
    return (rlen > 0 && parse_data_switch(resp, rlen) == 1) ? 0 : 1;
}
