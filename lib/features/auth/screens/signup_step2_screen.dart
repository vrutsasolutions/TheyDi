
import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:go_router/go_router.dart';

import '../../../core/constants/country_constants.dart';
import '../../../core/constants/location_constants.dart';
import '../../../core/router/app_routes.dart';
import '../../../core/theme/app_theme.dart';
import '../../../shared/widgets/signup_progress_bar.dart';
import '../models/signup_data.dart';

class SignupStep2Screen extends StatefulWidget {
  final SignupData signupData;

  const SignupStep2Screen({
    super.key,
    required this.signupData,
  });

  @override
  State<SignupStep2Screen> createState() => _SignupStep2ScreenState();
}

class _SignupStep2ScreenState extends State<SignupStep2Screen> {
  final _searchController = TextEditingController();

  String _selectedCity = '';
  CountryConfig _country = CountryConstants.india;

  List<String> _filtered = LocationConstants.primaryCities;
  List<String> _filteredOtherCities = LocationConstants.otherCities;

  final Map<String, bool> _cityPhotoChecked = {};

  bool get _isIndia =>
      _country.isoCode == CountryConstants.india.isoCode;

  String _citySlug(String city) {
    return city.toLowerCase().trim().replaceAll(
          RegExp(r'\s+'),
          '_',
        );
  }

  Map<String, List<String>> get _uaeGroups {
    final query = _searchController.text.trim().toLowerCase();
    final result = <String, List<String>>{};

    for (final emirate in _country.states) {
      final cities = (_country.stateCities[emirate] ?? <String>[])
          .where(
            (city) =>
                query.isEmpty ||
                city.toLowerCase().contains(query) ||
                emirate.toLowerCase().contains(query),
          )
          .toList();

      if (cities.isNotEmpty) {
        result[emirate] = cities;
      }
    }

    return result;
  }

  bool _cityHasPhoto(String city) {
    return _cityPhotoChecked.putIfAbsent(city, () => true);
  }

  void _markNoPhoto(String city) {
    _cityPhotoChecked[city] = false;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _onCountryChanged(CountryConfig country) {
    setState(() {
      _country = country;
      _selectedCity = '';
      _searchController.clear();

      widget.signupData.country = country.name;

      _filtered = LocationConstants.primaryCities;
      _filteredOtherCities = LocationConstants.otherCities;
    });
  }

  void _onSearch(String query) {
    setState(() {
      if (query.trim().isEmpty) {
        _filtered = LocationConstants.primaryCities;
        _filteredOtherCities = LocationConstants.otherCities;
      } else {
        final search = query.toLowerCase();

        _filtered = LocationConstants.primaryCities
            .where((city) => city.toLowerCase().contains(search))
            .toList();

        _filteredOtherCities = LocationConstants.otherCities
            .where((city) => city.toLowerCase().contains(search))
            .toList();
      }
    });
  }

  void _onCityTap(String city) {
    setState(() {
      _selectedCity = city;
    });

    widget.signupData.city = city;
    widget.signupData.country = _country.name;

    context.push(
      AppRoutes.signupStep3,
      extra: widget.signupData,
    );
  }

  // Loads PNG first, then JPG, then displays a fallback.
  Widget _buildCityImage(
    String slug, {
    required bool pngFirst,
    required Widget fallback,
  }) {
    final firstExtension = pngFirst ? 'png' : 'jpg';
    final secondExtension = pngFirst ? 'jpg' : 'png';

    return Image.asset(
      'assets/images/cities/$slug.$firstExtension',
      fit: BoxFit.cover,
      filterQuality: FilterQuality.high,
      errorBuilder: (_, __, ___) {
        return Image.asset(
          'assets/images/cities/$slug.$secondExtension',
          fit: BoxFit.cover,
          filterQuality: FilterQuality.high,
          errorBuilder: (_, __, ___) => fallback,
        );
      },
    );
  }

  Widget _buildIconFallback(
    String? iconPath,
    String city,
    bool isSelected,
  ) {
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (iconPath != null)
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: Image.asset(
                iconPath,
                width: 55,
                height: 55,
                fit: BoxFit.contain,
              ),
            )
          else
            Icon(
              Icons.location_city,
              size: 44,
              color: isSelected
                  ? Colors.white70
                  : TheyDiColors.textMuted,
            ),
          const SizedBox(height: 10),
          Text(
            city,
            textAlign: TextAlign.center,
            style: TheyDiTextStyles.labelMedium.copyWith(
              color: isSelected ? Colors.white : Colors.black,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCityCardContent(String city, bool isSelected) {
    final iconPath = LocationConstants.cityIcons[city];
    final slug = _citySlug(city);

    if (!_cityHasPhoto(city)) {
      return _buildIconFallback(iconPath, city, isSelected);
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        _buildCityImage(
          slug,
          pngFirst: true,
          fallback: Builder(
            builder: (context) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && _cityPhotoChecked[city] != false) {
                  setState(() {
                    _markNoPhoto(city);
                  });
                }
              });

              return _buildIconFallback(
                iconPath,
                city,
                isSelected,
              );
            },
          ),
        ),
        Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.transparent,
                Colors.black.withOpacity(0.65),
              ],
              stops: const [0.35, 1.0],
            ),
          ),
        ),
        if (isSelected)
          Container(
            color: TheyDiColors.primary.withOpacity(0.35),
          ),
        Positioned(
          left: 12,
          right: 12,
          bottom: 10,
          child: Text(
            city,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w700,
              fontSize: 15,
              shadows: [
                Shadow(
                  color: Colors.black54,
                  blurRadius: 4,
                ),
              ],
            ),
          ),
        ),
        if (isSelected)
          const Positioned(
            top: 8,
            right: 8,
            child: CircleAvatar(
              radius: 12,
              backgroundColor: Colors.white,
              child: Icon(
                Icons.check,
                size: 16,
                color: Color(0xFF12B76A),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildIndiaCityCard(String city, int index) {
    final isSelected = city == _selectedCity;
    final hasPhoto = _cityHasPhoto(city);

    return GestureDetector(
      onTap: () => _onCityTap(city),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          gradient: (!hasPhoto && isSelected)
              ? TheyDiColors.gradientPrimary
              : null,
          color: (!hasPhoto && !isSelected)
              ? TheyDiColors.card
              : null,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: isSelected
                ? const Color(0xFF12B76A)
                : TheyDiColors.divider,
            width: isSelected ? 2.5 : 1,
          ),
          boxShadow: [
            BoxShadow(
              color: isSelected
                  ? TheyDiColors.primary.withOpacity(0.25)
                  : Colors.black.withOpacity(0.06),
              blurRadius: isSelected ? 14 : 8,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: _buildCityCardContent(city, isSelected),
      ),
    )
        .animate(delay: Duration(milliseconds: 20 * index))
        .fade(duration: 250.ms)
        .scale();
  }

  Widget _buildOtherCity(String city, int index) {
    return InkWell(
      onTap: () => _onCityTap(city),
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(
          vertical: 14,
          horizontal: 4,
        ),
        decoration: const BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: Color(0xFFEAEAEA),
            ),
          ),
        ),
        child: Row(
          children: [
            Icon(
              Icons.location_on_outlined,
              size: 16,
              color: TheyDiColors.textMuted,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                city,
                style: TheyDiTextStyles.bodyMedium,
              ),
            ),
            const Icon(
              Icons.chevron_right,
              size: 18,
              color: TheyDiColors.textMuted,
            ),
          ],
        ),
      ),
    )
        .animate(delay: Duration(milliseconds: 15 * index))
        .fade(duration: 200.ms);
  }

  Widget _buildIndiaSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Popular Cities',
          style: TheyDiTextStyles.displayMedium.copyWith(
            fontSize: 20,
          ),
        ),
        const SizedBox(height: 16),
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate:
              const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            crossAxisSpacing: 12,
            mainAxisSpacing: 12,
            childAspectRatio: 1.2,
          ),
          itemCount: _filtered.length,
          itemBuilder: (context, index) {
            return _buildIndiaCityCard(_filtered[index], index);
          },
        ),
        const SizedBox(height: 28),
        Text(
          'Other Cities',
          style: TheyDiTextStyles.labelMedium.copyWith(
            fontSize: 18,
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 12),
        ListView.separated(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: _filteredOtherCities.length,
          separatorBuilder: (_, __) => const Divider(height: 1),
          itemBuilder: (context, index) {
            return _buildOtherCity(
              _filteredOtherCities[index],
              index,
            );
          },
        ),
      ],
    );
  }

  Widget _buildUaeEmirateCard(String emirate) {
    final slug = _citySlug(emirate);

    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: Stack(
        fit: StackFit.expand,
        children: [
          _buildCityImage(
            slug,
            pngFirst: false,
            fallback: Container(
              color: TheyDiColors.card,
              child: const Icon(
                Icons.location_city,
                size: 36,
              ),
            ),
          ),
          Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.transparent,
                  Colors.black.withOpacity(0.75),
                ],
              ),
            ),
          ),
          Positioned(
            left: 12,
            bottom: 12,
            right: 8,
            child: Text(
              emirate,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUaeSection() {
    final emirates = _country.states;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Popular Cities',
          style: TheyDiTextStyles.displayMedium.copyWith(
            fontSize: 20,
          ),
        ),
        const SizedBox(height: 16),

        // Seven UAE emirate destination cards.
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate:
              const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            crossAxisSpacing: 12,
            mainAxisSpacing: 12,
            childAspectRatio: 1.2,
          ),
          itemCount: emirates.length,
          itemBuilder: (context, index) {
            return _buildUaeEmirateCard(emirates[index]);
          },
        ),

        const SizedBox(height: 28),

        Text(
          'All UAE Cities',
          style: TheyDiTextStyles.displayMedium.copyWith(
            fontSize: 20,
          ),
        ),
        const SizedBox(height: 16),

        // Cities grouped under their emirates.
        for (final entry in _uaeGroups.entries) ...[
          Text(
            entry.key,
            style: TheyDiTextStyles.labelMedium.copyWith(
              fontSize: 16,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 6),
          for (final city in entry.value)
            _buildOtherCity(city, 0),
          const SizedBox(height: 18),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            Color.lerp(
              TheyDiColors.cardLight,
              TheyDiColors.accent,
              0.4,
            )!,
            TheyDiColors.cardLight,
            TheyDiColors.surface,
          ],
          stops: const [0.0, 0.4, 1.0],
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
        ),
      ),
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 8, 16, 0),
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(
                        Icons.arrow_back_ios_new,
                        size: 20,
                      ),
                      color: TheyDiColors.textPrimary,
                      onPressed: () => context.pop(),
                    ),
                    const Expanded(
                      child: SignupProgressBar(
                        step: 2,
                        totalSteps: 5,
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Text(
                            _isIndia
                                ? 'Pick your city'
                                : 'Pick your emirate & city',
                            style: TheyDiTextStyles.displayMedium,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Container(
                          width: 130,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                          ),
                          decoration: BoxDecoration(
                            color: TheyDiColors.cardLight,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: TheyDiColors.divider,
                            ),
                          ),
                          child: DropdownButtonHideUnderline(
                            child: DropdownButton<String>(
                              isExpanded: true,
                              isDense: true,
                              value: _country.name,
                              icon: const Icon(
                                Icons.keyboard_arrow_down,
                                size: 20,
                              ),
                              selectedItemBuilder: (_) =>
                                  CountryConstants.all
                                      .map(
                                        (country) => Align(
                                          alignment:
                                              Alignment.centerLeft,
                                          child: Text(
                                            country.isoCode == 'ae'
                                                ? 'UAE'
                                                : country.name,
                                            style: TheyDiTextStyles
                                                .bodyMedium
                                                .copyWith(
                                              fontWeight:
                                                  FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                      )
                                      .toList(),
                              items: CountryConstants.all
                                  .map(
                                    (country) => DropdownMenuItem(
                                      value: country.name,
                                      child: Text(
                                        country.name,
                                        style: TheyDiTextStyles
                                            .bodyMedium,
                                      ),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (value) {
                                if (value != null) {
                                  _onCountryChanged(
                                    CountryConstants.byName(value),
                                  );
                                }
                              },
                            ),
                          ),
                        ).animate().fade(duration: 400.ms),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Step 2 of 5 — Where do you hang out?',
                      style: TheyDiTextStyles.bodySmall,
                    )
                        .animate(delay: 80.ms)
                        .fade(duration: 300.ms),
                    const SizedBox(height: 20),
                    Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withOpacity(0.05),
                            blurRadius: 10,
                            offset: const Offset(0, 3),
                          ),
                        ],
                      ),
                      child: TextField(
                        controller: _searchController,
                        onChanged: (query) {
                          _onSearch(query);
                        },
                        style: TheyDiTextStyles.bodyMedium,
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: TheyDiColors.cardLight,
                          hintText: 'Search city...',
                          prefixIcon: const Icon(
                            Icons.search,
                            size: 20,
                          ),
                          contentPadding:
                              const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 12,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide.none,
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide.none,
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: const BorderSide(
                              color: TheyDiColors.primary,
                              width: 1.5,
                            ),
                          ),
                        ),
                      ),
                    ).animate(delay: 150.ms).fade(duration: 300.ms),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(
                    24,
                    0,
                    24,
                    24,
                  ),
                  child: _isIndia
                      ? _buildIndiaSection()
                      : _buildUaeSection(),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
