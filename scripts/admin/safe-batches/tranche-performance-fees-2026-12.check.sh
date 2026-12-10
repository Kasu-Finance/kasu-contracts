#!/usr/bin/env bash
# Reads back the scheduled tranche performance fees. Usage: ./tranche-performance-fees-2026-12.check.sh [epoch]
# Without an argument it checks the next epoch of each chain. Needs `cast` (foundry). Read-only.
set -euo pipefail
fail=0
check() { # rpc sv pool tranche expected label
  local e=${EPOCH:-$(( $(cast call "$2" 'currentEpochNumber()(uint256)' --rpc-url "$1" | awk '{print $1}') + 1 ))}
  local got; got=$(cast call "$2" 'performanceFeeForEpoch(address,address,uint256)(uint256)' "$3" "$4" "$e" --rpc-url "$1" | awk '{print $1}')
  if [ "$got" = "$5" ]; then echo "ok   $6 epoch $e = $got"; else echo "FAIL $6 epoch $e = $got, expected $5"; fail=1; fi
}
EPOCH=${1:-}

# Base
check 'https://mainnet.base.org' 0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69 0xc987350716Fe4a7d674C3591c391D29eBA26B8Ce 0x018eE6de5F5BdC6FEb047Ffda25d69B41CFbBe9D 2000 'Base Taxation Funding (Tax Pay) Junior'
check 'https://mainnet.base.org' 0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69 0xc987350716Fe4a7d674C3591c391D29eBA26B8Ce 0xe2024d80C5dCc1E2F552F7685B9E957Da3d2817E 1700 'Base Taxation Funding (Tax Pay) Mezzanine'
check 'https://mainnet.base.org' 0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69 0xc987350716Fe4a7d674C3591c391D29eBA26B8Ce 0x70c5Bc8D18366Fb7C190514dd9BBaff937Fe2F38 1500 'Base Taxation Funding (Tax Pay) Senior (Upper Mezzanine)'
check 'https://mainnet.base.org' 0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69 0xc347a9e4AEC8c8d11a149d2907Deb2bF23b81C6F 0xD29745A57802303c994E5F6CC83E68224989Ae09 2000 'Base Professional Fee Funding Junior'
check 'https://mainnet.base.org' 0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69 0xc347a9e4AEC8c8d11a149d2907Deb2bF23b81C6F 0xD59275cEB52D97aF56c1883188ea8fB5F369e9d8 1700 'Base Professional Fee Funding Mezzanine'
check 'https://mainnet.base.org' 0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69 0xc347a9e4AEC8c8d11a149d2907Deb2bF23b81C6F 0x396E79FFbb9aFc503c045b4f88ca7F393557aa59 1500 'Base Professional Fee Funding Senior (Upper Mezzanine)'
check 'https://mainnet.base.org' 0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69 0x03F93C8cAa9A82e000d35673ba34a4C0E6e117A2 0x413FD1DcdeF10971E087A47d94DA727A974EEF8F 2000 'Base Whole Ledger Funding Junior'
check 'https://mainnet.base.org' 0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69 0x03F93C8cAa9A82e000d35673ba34a4C0E6e117A2 0x493024ec48671B8eeC3737946d7412E437CEE343 1700 'Base Whole Ledger Funding Mezzanine'
check 'https://mainnet.base.org' 0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69 0x03F93C8cAa9A82e000d35673ba34a4C0E6e117A2 0xDDF4DbD570024f22FFc235Ae582fC2fB6E4222b8 1500 'Base Whole Ledger Funding Senior (Upper Mezzanine)'

# XDC AUDD
check 'https://rpc.primenumbers.xyz/' 0x34d17c9DD1f31Fb34757DE923EC083601d0eDFFe 0x20F42FB45f91657aCf9528b99a5a16d0229C7800 0x08271eedcee53c38fAf423CF0A14582dA64C2d4F 2000 'XDC AUDD Taxation Funding (Tax Pay) Junior'
check 'https://rpc.primenumbers.xyz/' 0x34d17c9DD1f31Fb34757DE923EC083601d0eDFFe 0x20F42FB45f91657aCf9528b99a5a16d0229C7800 0xdd18A8fFDA3d307CA500ED29679876cdace7b91A 1700 'XDC AUDD Taxation Funding (Tax Pay) Mezzanine'
check 'https://rpc.primenumbers.xyz/' 0x34d17c9DD1f31Fb34757DE923EC083601d0eDFFe 0x20F42FB45f91657aCf9528b99a5a16d0229C7800 0x4e3BBFCC8508e139f7Eb7b2C0a62320558EB8429 1500 'XDC AUDD Taxation Funding (Tax Pay) Senior (Upper Mezzanine)'
check 'https://rpc.primenumbers.xyz/' 0x34d17c9DD1f31Fb34757DE923EC083601d0eDFFe 0x3b7cb493Aa22f731DB2ab424D918e7375E00F6A9 0x8AB288DCdA530aDdd731e3C8667B391b211428fD 2000 'XDC AUDD Whole Ledger Funding Junior'
check 'https://rpc.primenumbers.xyz/' 0x34d17c9DD1f31Fb34757DE923EC083601d0eDFFe 0x3b7cb493Aa22f731DB2ab424D918e7375E00F6A9 0xC4C38826AbEDd417d4931DC78C19388850982bff 1700 'XDC AUDD Whole Ledger Funding Mezzanine'
check 'https://rpc.primenumbers.xyz/' 0x34d17c9DD1f31Fb34757DE923EC083601d0eDFFe 0x3b7cb493Aa22f731DB2ab424D918e7375E00F6A9 0xCa89043ac73Ef444DECac74F6BE16c73E24e1591 1500 'XDC AUDD Whole Ledger Funding Senior (Upper Mezzanine)'
check 'https://rpc.primenumbers.xyz/' 0x34d17c9DD1f31Fb34757DE923EC083601d0eDFFe 0xEDa50C91a8c4CA8A83652b8542c0b3BD00A71fad 0x28a96CCb218dC3ddEAcf2D025EDc26c870D156Ec 2000 'XDC AUDD Professional Fee Funding Junior'
check 'https://rpc.primenumbers.xyz/' 0x34d17c9DD1f31Fb34757DE923EC083601d0eDFFe 0xEDa50C91a8c4CA8A83652b8542c0b3BD00A71fad 0x1B2a9546f276c80f84aD683Ab150B074ABC17EE4 1700 'XDC AUDD Professional Fee Funding Mezzanine'
check 'https://rpc.primenumbers.xyz/' 0x34d17c9DD1f31Fb34757DE923EC083601d0eDFFe 0xEDa50C91a8c4CA8A83652b8542c0b3BD00A71fad 0x5C7C5AfEfBa74F2EF24BB65D10c52622850DA4Fa 1500 'XDC AUDD Professional Fee Funding Senior (Upper Mezzanine)'

exit $fail
