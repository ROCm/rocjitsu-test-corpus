#include "runner.hpp"

namespace {
constexpr const char *checkpoints[] = {
#include "guitar_hero_rdna3/checkpoints.inc"
#include "rdna35_checkpoints.inc"
};
} // namespace

int main(int argc, char **argv) {
  return guitar_hero::run(argc, argv,
                          {"guitar_hero_rdna35", "gfx1151",
                           "guitar_hero_rdna35.hsaco", checkpoints,
                           std::size(checkpoints)});
}
