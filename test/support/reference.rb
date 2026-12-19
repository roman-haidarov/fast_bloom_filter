# frozen_string_literal: true

module Reference
  MASK = (1 << 64) - 1
  MURMUR_SEED = 0x9747b28c
  CHECKSUM_SEED = 0x2545f491
  C1 = 0x87c37b91114253d5
  C2 = 0x4cf5ad432745937f

  module_function

  def rotl(x, r)
    ((x << r) | (x >> (64 - r))) & MASK
  end

  def fmix(k)
    k ^= k >> 33
    k = (k * 0xff51afd7ed558ccd) & MASK
    k ^= k >> 33
    k = (k * 0xc4ceb9fe1a85ec53) & MASK
    k ^ (k >> 33)
  end

  def murmur3_128(bytes, seed = MURMUR_SEED)
    data = bytes.b
    len = data.bytesize
    h1 = h2 = seed
    nblocks = len / 16
    data[0, nblocks * 16].unpack("Q<*").each_slice(2) do |k1, k2|
      k1 = (rotl((k1 * C1) & MASK, 31) * C2) & MASK
      h1 = ((rotl(h1 ^ k1, 27) + h2) * 5 + 0x52dce729) & MASK
      k2 = (rotl((k2 * C2) & MASK, 33) * C1) & MASK
      h2 = ((rotl(h2 ^ k2, 31) + h1) * 5 + 0x38495ab5) & MASK
    end
    tail = data.byteslice(nblocks * 16, len & 15).bytes
    k1 = k2 = 0
    tail.each_with_index do |byte, i|
      if i < 8 then k1 |= byte << (8 * i) else k2 |= byte << (8 * (i - 8)) end
    end
    h2 ^= (rotl((k2 * C2) & MASK, 33) * C1) & MASK if tail.size > 8
    h1 ^= (rotl((k1 * C1) & MASK, 31) * C2) & MASK unless tail.empty?
    h1 ^= len
    h2 ^= len
    h1 = (h1 + h2) & MASK
    h2 = (h2 + h1) & MASK
    h1 = fmix(h1)
    h2 = fmix(h2)
    h1 = (h1 + h2) & MASK
    [h1, (h2 + h1) & MASK]
  end

  def mixed_positions(h1, h2, m, k)
    Array.new(k) { |i| (fmix((h1 + i * h2) & MASK) * m) >> 64 }
  end

  def legacy_positions(h1, h2, m, k)
    Array.new(k) { |i| ((h1 + i * h2) & MASK) % m }
  end

  def positions(key, m, k, probe)
    h1, h2 = murmur3_128(key)
    probe == :mixed ? mixed_positions(h1, h2, m, k) : legacy_positions(h1, h2, m, k)
  end

  Layer = Struct.new(:capacity, :count, :nbytes, :k, :probe, :bits, keyword_init: true)

  def parse(dump)
    s = dump.b
    v2 = s.start_with?("FBLF")
    head = s.unpack("a4 L< E E Q< Q< Q<")
    off = 48
    layers = Array.new(head[6]) do
      cap, cnt, nbytes, k, probe = s.byteslice(off, 32).unpack("Q< Q< Q< L< L<")
      off += 32
      bits = s.byteslice(off, nbytes)
      off += nbytes
      Layer.new(capacity: cap, count: cnt, nbytes: nbytes, k: k, probe: probe, bits: bits)
    end
    { format: v2 ? 2 : 1, error_rate: head[2], tightening: head[3], initial_capacity: head[4],
      total_count: head[5], layers: layers, checksum: v2 ? s.byteslice(off, 8).unpack1("Q<") : nil }
  end

  def build_v2(error_rate:, tightening:, initial_capacity:, total_count:, layers:)
    body = ["FBLF", 2, error_rate, tightening, initial_capacity, total_count, layers.size]
           .pack("a4 L< E E Q< Q< Q<")
    layers.each do |l|
      bits = l.bits || ("\0".b * l.nbytes)
      body << [l.capacity, l.count, l.nbytes, l.k, l.probe].pack("Q< Q< Q< L< L<") << bits
    end
    with_checksum(body)
  end

  def with_checksum(body)
    body = body.b
    body + [murmur3_128(body, CHECKSUM_SEED)[0]].pack("Q<")
  end

  def set_bits(bits)
    bits.unpack("C*").each_with_index.flat_map do |byte, i|
      (0..7).select { |b| byte[b] == 1 }.map { |b| i * 8 + b }
    end
  end
end
