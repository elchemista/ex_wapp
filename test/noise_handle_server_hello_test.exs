defmodule ExWapp.NoiseHandleServerHelloTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias ExWapp.Noise
  alias ExWapp.Noise.Handshake
  alias ExWapp.Store
  alias ExWapp.Transport.Frame

  alias WAWebProtobufsWa6.HandshakeMessage
  alias WAWebProtobufsCert.CertChain
  alias WAWebProtobufsCert.CertChain.NoiseCertificate
  alias WAWebProtobufsCert.CertChain.NoiseCertificate.Details

  @noise_pattern "Noise_XX_25519_AESGCM_SHA256\x00\x00\x00\x00"
  @issuer_serial 0

  describe "handle_server_hello/2" do
    test "completes the handshake and derives usable transport keys" do
      parent = self()

      verifier = fn cert_bytes, static_plain ->
        send(parent, {:cert_verified, cert_bytes, static_plain})
        :ok
      end

      store = store_fixture()

      {:ok, client_hello, noise} =
        Noise.init(
          store: store,
          certificate_verifier: verifier
        )

      assert byte_size(client_hello) > 0

      {:ok,
       %HandshakeMessage{clientHello: %HandshakeMessage.ClientHello{ephemeral: client_ephemeral}}} =
        HandshakeMessage.decode(client_hello)

      server = build_server_hello(client_ephemeral)

      assert {:ok, client_finish, new_noise} = Noise.handle_server_hello(noise, server.payload)
      assert byte_size(client_finish) > 300

      static_pub = server.static_pub
      server_certificate = server.certificate
      assert_receive {:cert_verified, ^server_certificate, ^static_pub}

      assert new_noise.phase == :transport
      refute is_nil(new_noise.cipher_ref)
      assert new_noise.tx_counter == 0
      assert new_noise.rx_counter == 0
      assert byte_size(new_noise.tx_key) == 32
      assert byte_size(new_noise.rx_key) == 32

      persisted = Store.load!(store)
      assert %{noise: noise_store} = persisted
      assert noise_store[:handshake_hash] == new_noise.handshake_hash
      assert noise_store[:handshake_salt] == new_noise.handshake_salt
      assert noise_store[:server_static] == static_pub
      assert noise_store[:server_certificate] == server_certificate
      assert byte_size(noise_store[:handshake_salt]) == 32

      {:ok, server_keys} = process_client_finish(server, client_finish)
      assert new_noise.handshake_hash == server_keys.handshake_hash
      assert new_noise.tx_key == server_keys.read_key
      assert new_noise.rx_key == server_keys.write_key

      assert_encryption_round_trip(new_noise, server_keys)
    end

    test "returns a structured error for a corrupt authenticated ServerHello" do
      store = store_fixture()

      {:ok, client_hello, noise} =
        Noise.init(store: store, certificate_verifier: fn _, _ -> :ok end)

      {:ok,
       %HandshakeMessage{clientHello: %HandshakeMessage.ClientHello{ephemeral: client_ephemeral}}} =
        HandshakeMessage.decode(client_hello)

      server = build_server_hello(client_ephemeral)
      {:ok, %HandshakeMessage{serverHello: hello}} = HandshakeMessage.decode(server.payload)

      corrupt_hello = %{hello | static: flip_last_byte(hello.static)}

      corrupt_payload =
        %HandshakeMessage{serverHello: corrupt_hello}
        |> HandshakeMessage.encode!()
        |> elem(0)
        |> IO.iodata_to_binary()

      assert {:error, {:handshake_client_finish, :decrypt_failed}} =
               Noise.handle_server_hello(noise, corrupt_payload)

      assert noise.phase == :handshake
      assert noise.tx_counter == 0
      assert noise.rx_counter == 0
    end
  end

  defp build_server_hello(client_ephemeral) do
    {server_ephemeral_pub, server_ephemeral_priv} = :crypto.generate_key(:ecdh, :x25519)
    {server_static_pub, server_static_priv} = :crypto.generate_key(:ecdh, :x25519)

    intermediate_details =
      %Details{serial: 1, issuerSerial: @issuer_serial, key: random_bytes(32)}
      |> Details.encode!()
      |> elem(0)
      |> IO.iodata_to_binary()

    leaf_details =
      %Details{serial: 2, issuerSerial: 1, key: server_static_pub}
      |> Details.encode!()
      |> elem(0)
      |> IO.iodata_to_binary()

    certificate_plain =
      %CertChain{
        intermediate: %NoiseCertificate{details: intermediate_details, signature: nil},
        leaf: %NoiseCertificate{details: leaf_details, signature: nil}
      }
      |> CertChain.encode!()
      |> elem(0)
      |> IO.iodata_to_binary()

    handshake =
      Handshake.new(@noise_pattern, Frame.header())
      |> Handshake.authenticate(client_ephemeral)
      |> Handshake.authenticate(server_ephemeral_pub)

    {:ok, handshake} =
      Handshake.mix_shared_secret(handshake, server_ephemeral_priv, client_ephemeral)

    {handshake, static_cipher} = Handshake.encrypt(handshake, server_static_pub)

    {:ok, handshake} =
      Handshake.mix_shared_secret(handshake, server_static_priv, client_ephemeral)

    {handshake, payload_cipher} = Handshake.encrypt(handshake, certificate_plain)

    server_hello = %HandshakeMessage.ServerHello{
      ephemeral: server_ephemeral_pub,
      static: static_cipher,
      payload: payload_cipher
    }

    {:ok, message_io, _size} =
      HandshakeMessage.encode(%HandshakeMessage{serverHello: server_hello})

    %{
      payload: IO.iodata_to_binary(message_io),
      handshake: handshake,
      eph_priv: server_ephemeral_priv,
      static_priv: server_static_priv,
      static_pub: server_static_pub,
      certificate: certificate_plain
    }
  end

  defp process_client_finish(server, client_finish_payload) do
    {:ok, %HandshakeMessage{clientFinish: client_finish}} =
      HandshakeMessage.decode(client_finish_payload)

    with {:ok, handshake, client_static_pub} <-
           Handshake.decrypt(server.handshake, client_finish.static),
         {:ok, handshake} <-
           Handshake.mix_shared_secret(handshake, server.eph_priv, client_static_pub),
         {:ok, handshake, _payload_plain} <-
           Handshake.decrypt(handshake, client_finish.payload) do
      {client_write, client_read} = Handshake.derive_transport_keys(handshake)

      {:ok,
       %{
         write_key: client_read,
         read_key: client_write,
         handshake_hash: handshake.hash
       }}
    end
  end

  defp assert_encryption_round_trip(
         noise,
         %{write_key: server_write, read_key: server_read}
       ) do
    plaintext = "hello"

    assert {:ok, ciphertext, noise_after_tx} = Noise.encrypt(noise, plaintext)

    assert decrypt_with_key(server_read, 0, ciphertext) == plaintext

    reply = "world"

    {server_cipher, server_tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, server_write, nonce(0), reply, <<>>, true)

    server_payload = server_cipher <> server_tag

    assert {:ok, reply_plain, noise_after_rx} = Noise.decrypt(noise_after_tx, server_payload)

    assert reply_plain == reply
    assert noise_after_tx.tx_counter == 1
    assert noise_after_rx.rx_counter == 1
  end

  defp decrypt_with_key(key, counter, payload) do
    cipher_size = byte_size(payload) - 16
    <<cipher::binary-size(^cipher_size), tag::binary-size(16)>> = payload

    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce(counter), cipher, <<>>, tag, false) do
      :error -> flunk("failed to decrypt test payload")
      plaintext -> plaintext
    end
  end

  defp nonce(counter), do: <<0::unsigned-size(64), counter::unsigned-size(32)>>

  defp random_bytes(size), do: :crypto.strong_rand_bytes(size)

  defp flip_last_byte(binary) do
    size = byte_size(binary) - 1
    <<prefix::binary-size(^size), last>> = binary
    prefix <> <<Bitwise.bxor(last, 1)>>
  end

  defp store_fixture do
    tmp_dir = Path.join(System.tmp_dir!(), "ex_wapp_tests")
    :ok = File.mkdir_p(tmp_dir)
    path = Path.join(tmp_dir, "store_#{System.unique_integer([:positive])}.etf")

    store = Store.Ets.new(path: path)

    on_exit(fn -> File.rm(path) end)

    store
  end
end
