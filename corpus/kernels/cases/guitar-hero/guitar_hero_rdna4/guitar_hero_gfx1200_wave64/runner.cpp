#include "runner.hpp"

namespace {
constexpr const char *checkpoints[] = {
#include "../guitar_hero_wave64/checkpoints.inc"
};
} // namespace

int main(int argc, char **argv) {
  return guitar_hero::run(argc, argv,
                          {"guitar_hero_wave64", "gfx1200",
                           "guitar_hero_rdna4_gfx1200.hsaco", checkpoints,
                           std::size(checkpoints)});
}
