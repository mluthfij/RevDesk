package com.revdesk.client;

/** Camera messages: byte layouts must match the host's CameraProtocolTests. */
public final class CameraProtocolTest {
    public static void main(String[] args) throws Exception {
        // enabled, back, shortSide 1080, 24 fps, 4000 kbps (CameraRequestPayload.encode on the Mac).
        byte[] request = {1, 1, 0x04, 0x38, 24, 0x0F, (byte) 0xA0};
        Protocol.CameraRequest r = Protocol.decodeCameraRequest(request, request.length);
        check(r.enabled && r.facing == Protocol.CAMERA_FACING_BACK, "enabled, back camera");
        check(r.shortSide == 1080 && r.fps == 24 && r.bitrateKbps == 4000, "size, fps, bitrate");
        boolean threw = false;
        try {
            Protocol.decodeCameraRequest(new byte[] {2, 0, 0, 0, 0, 0, 0}, 7);
        } catch (Protocol.WireFormatException e) {
            threw = true;
        }
        check(threw, "cameraRequest > 1 is rejected");

        byte[] status = Protocol.encodeCameraStatus(Protocol.CAMERA_ACTIVE, Protocol.CAMERA_FACING_FRONT, 1280, 720, -90);
        check(java.util.Arrays.equals(status, new byte[] {1, 0, 0x05, 0x00, 0x02, (byte) 0xD0, 3}),
                "status bytes, rotation as quarter turns");

        byte[] frame = Protocol.encodeCameraFrame(Protocol.CAMERA_FLAG_KEYFRAME, 0x0102030405L,
                new byte[] {9, 0, 0, 0, 1, 0x65, 9}, 1, 5);
        check(frame.length == Protocol.CAMERA_FRAME_HEADER + 5 && frame[0] == 1, "frame header");
        check(frame[4] == 0x01 && frame[8] == 0x05 && frame[9] == 0 && frame[13] == 0x65, "pts and payload");
        check(Protocol.maxPayload(Protocol.MSG_CAMERA_FRAME) == Protocol.MAX_CAMERA_FRAME_PAYLOAD, "frame limit");
        System.out.println("CameraProtocolTest OK");
    }

    private static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }
}
