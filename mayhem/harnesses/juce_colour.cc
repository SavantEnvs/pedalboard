// pedalboard's JuceHeader.h pulls in the juce_graphics headers, whose static
// juce::Colours constants need juce::Colour's constructors. The readers do not
// use graphics, so instead of the whole juce_graphics module (freetype, X11)
// only JUCE's own juce_Colour.cpp is compiled, the way the module's unity
// file includes it.
#include "JuceHeader.h"
#include <juce_graphics/colour/juce_Colour.cpp>
