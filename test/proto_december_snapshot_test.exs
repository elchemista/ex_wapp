defmodule ExWapp.ProtoDecemberSnapshotTest do
  use ExUnit.Case, async: true

  alias WAWebProtobufsCert.CertChain
  alias WAWebProtobufsCert.CertChain.NoiseCertificate.Details
  alias WAWebProtobufsE2E.Message
  alias WAWebProtobufsHistorySync.HistorySync
  alias WAWebProtobufsWa6.HandshakeMessage

  # Independent protoc --encode fixtures from whatsmeow 64f7de68a738bd9960b30bad8072fb460454f478.
  test "the client hello and certificate details share the same authentication profile" do
    hello = decode_fixture(HandshakeMessage, "120D0A09657068656D6572616C6001")
    assert hello.clientHello.serverAuthProfile == :XED25519_X25519

    chain =
      decode_fixture(CertChain, "0A1C0A10082A10001A036B65793203616C74400112037369671A03616C74")

    assert chain.leaf.signature == "sig"
    assert chain.leaf.altSignature == "alt"
    details = Details.decode!(chain.leaf.details)
    assert details.key == "key"
    assert details.altKey == "alt"
    assert details.certificateProfile == hello.clientHello.serverAuthProfile
  end

  test "protocol messages carry a WASA pairing confirmation" do
    message =
      decode_fixture(Message, "621B102FEA021608011205726F7574651A066469676573742203746167")

    assert message.protocolMessage.type == :WASA_PAIRING_CONFIRM
    confirm = message.protocolMessage.wasaPairingConfirm
    assert confirm.pairingSuite == :WASA_PAIRING_SUITE_X25519
    assert confirm.pairingRoutingToken == "route"
    assert confirm.offerDigest == "digest"
    assert confirm.confirmTag == "tag"
  end

  test "UPI payment requests preserve the nested QR image" do
    message = decode_fixture(Message, "FA08090A051A035550491001")
    assert message.upiQrImageMessage.isPaymentRequest
    assert message.upiQrImageMessage.imageMessage.caption == "UPI"
  end

  test "service calls retain the native call ID and caller device" do
    message = decode_fixture(Message, "521872160802120362697A1A093132333A32406C696422026964")
    context = message.call.serviceCallContext
    assert context.version == 2
    assert context.businessLid == "biz"
    assert context.callerDeviceJID == "123:2@lid"
    assert context.nativeCallID == "id"
  end

  test "history sync preserves versioned chat mode records" do
    history = decode_fixture(HistorySync, "08028A02150A07313233406C6964120A080110071A0464617461")
    assert history.syncType == :FULL
    assert [%{chatID: "123@lid", records: [record]}] = history.chatModeFutureProofStates
    assert %{fpVersion: 1, fpType: 7, fpBlob: "data"} = record
  end

  defp decode_fixture(module, hex) do
    bytes = Base.decode16!(hex)
    decoded = module.decode!(bytes)
    {encoded, size} = module.encode!(decoded)
    assert size == byte_size(bytes)
    assert module.decode!(IO.iodata_to_binary(encoded)) == decoded
    decoded
  end
end
