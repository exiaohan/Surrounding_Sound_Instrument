"""Generate equal-width glass note lanes centered on the real piano keys."""
from pathlib import Path


def generate(key_map, width=10):
    if len(key_map) != 2048 or width <= 0:
        raise ValueError('expected 2048 keyboard words and a positive bar width')
    words = [127] * 2048
    centers = []
    for note in range(21, 109):
        black = (note % 12) in (1, 3, 6, 8, 10)
        if black:
            positions = [x for x, word in enumerate(key_map[:1280])
                         if (word & 127) == note and word & 128]
        else:
            positions = [x for x, word in enumerate(key_map[:1280])
                         if ((word >> 9) & 127) == note]
        if not positions:
            raise ValueError(f'missing keyboard geometry for note {note}')
        center = (positions[0] + positions[-1]) // 2
        centers.append(center)
        start = center - width // 2
        group = 3 if note >= 87 else 2 if note >= 65 else 1 if note >= 43 else 0
        for pos in range(width):
            x = start + pos
            if not 0 <= x < 1280 or words[x] != 127:
                raise ValueError(f'overlapping or out-of-bounds bar for note {note}')
            shade = 1 if pos in (0, width - 1) else 2 if pos == 1 else 3 if pos < 4 else 0
            words[x] = (1 << 11) | (shade << 9) | (group << 7) | (note - 21)
    assert all(sum((w & 127) == lane and bool(w & (1 << 11)) for w in words) == width
               for lane in range(88))
    return words, centers


def main():
    root = Path(__file__).resolve().parents[1]
    key_map = [int(line, 16) for line in (root / 'piano_map.mem').read_text().splitlines() if line.strip()]
    words, centers = generate(key_map)
    (root / 'piano_bar_map.mem').write_text(''.join(f'{w:04X}\n' for w in words), encoding='ascii')
    print(f'Generated 88 equal 10-pixel bars; minimum center spacing {min(b-a for a,b in zip(centers,centers[1:]))} px.')


if __name__ == '__main__':
    main()
